import Foundation

/// Counts the tokens in every agent's own files.
///
/// Those files can be many gigabytes, so what was counted is kept and only
/// files that changed are read again. What was counted also stays when a file
/// goes: Claude Code deletes conversations after 30 days by default.
actor UsageService {
    /// Tokens of one model in one hour. Hours are counted from 1970, so the
    /// days come out right in any time zone.
    private struct Hour: Codable {
        let hour: Int
        let model: String
        var count: TokenCount
    }

    /// One conversation, or a file that holds none.
    private struct Entry: Codable {
        let agent: AgentKind
        var isHelper = false
        /// Of the file it was read from. Nil when that file has an entry of its
        /// own, as a database does.
        var stamp: String?
        var hours: [Hour] = []
        /// A number for each request counted here. A fork starts with a copy of
        /// another conversation, and its requests count once.
        var requests = Data()
        /// How far it was read, and a number for the bytes before that. While
        /// they are the same, the file has only grown.
        var end: Int?
        var ending: UInt64?
        /// Why its tokens could not be counted.
        var problem: String?
    }

    private struct Cache: Codable {
        static let currentVersion = 1
        var version = currentVersion
        var updatedAt: Date?
        var entries: [String: Entry] = [:]
    }

    private let cachePath: String
    private lazy var cache = load()
    private var running: Task<Void, Never>?
    /// Files that could not be read this time and may be next time.
    private var failures: [AgentKind: String] = [:]
    /// By the last refresh.
    private(set) var filesRead = 0

    init(cachePath: String) {
        self.cachePath = cachePath
    }

    private func load() -> Cache {
        let saved = FileManager.default.contents(atPath: cachePath).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
        return saved.flatMap { $0.version == Cache.currentVersion ? $0 : nil } ?? Cache()
    }

    /// When called during a refresh, waits for that one.
    func refresh(in environment: AgentEnvironment) async {
        if let running { return await running.value }
        let task = Task { await count(in: environment) }
        running = task
        await task.value
        running = nil
    }

    private struct File: Sendable {
        let agent: any AgentAdapter
        let path: String
        let stamp: String
        /// Where to start reading. 0 for the whole file.
        var start = 0
    }

    private func count(in environment: AgentEnvironment) async {
        failures = [:]
        filesRead = 0
        var changed: [File] = []
        for agent in Agents.all {
            for path in agent.usageFiles(in: environment) {
                // Taken before reading: what is written meanwhile is for next time.
                let old = cache.entries[agent.usageKey(path)]
                guard let stamp = Self.stamp(path), old?.stamp != stamp else { continue }
                var file = File(agent: agent, path: path, stamp: stamp)
                if let end = old?.end, let ending = old?.ending, Self.ending(path, at: end) == ending { file.start = end }
                changed.append(file)
            }
        }
        if !changed.isEmpty {
            var counted = Set<UInt64>()
            for entry in cache.entries.values { counted.formUnion(Self.numbers(entry.requests)) }
            await withTaskGroup(of: (File, Result<[ConversationUsage], any Error>).self) { group in
                var next = changed.makeIterator()
                func start() {
                    guard let file = next.next() else { return }
                    group.addTask { (file, Result { try file.agent.usage(in: file.path, from: file.start) }) }
                }
                for _ in 0..<4 { start() }
                while let (file, result) = await group.next() {
                    start()
                    filesRead += 1
                    store(result, of: file, counted: &counted)
                }
            }
        }
        cache.updatedAt = Date()
        if !changed.isEmpty { save() }
    }

    private func store(_ result: Result<[ConversationUsage], any Error>, of file: File, counted: inout Set<UInt64>) {
        let key = file.agent.usageKey(file.path)
        switch result {
        case .success(let conversations):
            for conversation in conversations {
                cache.entries[conversation.key] = file.agent.savesTotals
                    ? grown(conversation, file) : entry(conversation, file, counted: &counted)
            }
            cache.entries[key, default: Entry(agent: file.agent.kind)].stamp = file.stamp
        case .failure(let error as UncountedUsage):
            var entry = cache.entries[key] ?? Entry(agent: file.agent.kind)
            entry.stamp = file.stamp
            // Counted before it was packed.
            if entry.hours.isEmpty { entry.problem = error.reason }
            cache.entries[key] = entry
        case .failure(let error):
            failures[file.agent.kind] = (error as? SQLiteFile.Failure)?.message ?? error.localizedDescription
        }
    }

    private func entry(_ conversation: ConversationUsage, _ file: File, counted: inout Set<UInt64>) -> Entry {
        struct Slot: Hashable { let hour: Int, model: String }
        var hours: [Slot: TokenCount] = [:]
        var own: [UInt64] = []
        if let old = cache.entries[conversation.key] {
            if file.start > 0 {
                own = Self.numbers(old.requests)
                for hour in old.hours { hours[Slot(hour: hour.hour, model: hour.model)] = hour.count }
            } else {
                // It was read whole, so what was counted for it starts again.
                counted.subtract(Self.numbers(old.requests))
            }
        }
        for request in conversation.requests {
            let slot = Slot(hour: Self.hour(request.date), model: request.model)
            let number = Self.number(file.agent.kind.rawValue + "|" + request.id)
            if counted.insert(number).inserted {
                own.append(number)
                hours[slot, default: TokenCount()] += request.count
            } else {
                // Counted elsewhere. The conversation was still used then.
                hours[slot, default: TokenCount()] += TokenCount()
            }
        }
        return Entry(agent: file.agent.kind, isHelper: conversation.isHelper,
                     hours: hours.map { Hour(hour: $0.hour, model: $0.model, count: $1) },
                     requests: own.withUnsafeBytes { Data($0) },
                     end: conversation.end, ending: conversation.end.flatMap { Self.ending(file.path, at: $0) })
    }

    /// For an agent that saves only the total so far: what is new belongs to
    /// the hour it was saved in.
    private func grown(_ conversation: ConversationUsage, _ file: File) -> Entry {
        let hours = conversation.requests.map { Hour(hour: Self.hour($0.date), model: $0.model, count: $0.count) }
        var entry = Entry(agent: file.agent.kind, isHelper: conversation.isHelper, hours: hours)
        guard let now = hours.first, let old = cache.entries[conversation.key] else { return entry }
        let new = now.count - old.hours.reduce(TokenCount()) { $0 + $1.count }
        // Less than before is another conversation under the same id.
        guard min(new.input, new.cacheWrite, new.cacheRead, new.output) >= 0 else { return entry }
        entry.hours = old.hours
        if new != TokenCount() { entry.hours.append(Hour(hour: now.hour, model: now.model, count: new)) }
        return entry
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(
            atPath: (cachePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: cachePath), options: .atomic)
    }

    // MARK: - Report

    func report(
        agent: AgentKind?, period: UsagePeriod, now: Date = Date(), calendar: Calendar = .current
    ) -> UsageReport {
        func firstHour(_ period: UsagePeriod) -> Int {
            period.start(now: now, calendar: calendar).map { Int(($0.timeIntervalSince1970 / 3600).rounded(.down)) } ?? .min
        }
        let start = firstHour(period), week = firstHour(.week)
        var report = UsageReport(updatedAt: cache.updatedAt)
        var byAgent: [AgentKind: TokenCount] = [:], byModel: [String: TokenCount] = [:]
        var problems: [AgentKind: [String: Int]] = [:]
        for entry in cache.entries.values where agent == nil || entry.agent == agent {
            if let problem = entry.problem { problems[entry.agent, default: [:]][problem, default: 0] += 1 }
            var isInPeriod = false, isRecent = false
            for hour in entry.hours {
                if hour.count.used > 0 { report.hourly[hour.hour, default: 0] += hour.count.used }
                if hour.hour >= week { isRecent = true }
                guard hour.hour >= start else { continue }
                isInPeriod = true
                report.total += hour.count
                byAgent[entry.agent, default: TokenCount()] += hour.count
                byModel[hour.model, default: TokenCount()] += hour.count
                if entry.isHelper { report.subagentTokens[entry.agent, default: 0] += hour.count.used }
            }
            if !entry.isHelper {
                report.sessions += isInPeriod ? 1 : 0
                report.recentSessions += isRecent ? 1 : 0
            }
        }
        report.byAgent = byAgent.map { ($0, $1) }.sorted { ($1.count.used, $0.agent.rawValue) < ($0.count.used, $1.agent.rawValue) }
        report.byModel = Dictionary(byModel.map { (modelFamily($0), $1) }, uniquingKeysWith: +)
            .map { ($0, $1) }.sorted { ($1.count.used, $0.model) < ($0.count.used, $1.model) }

        var days: [Date: Int] = [:]
        for (hour, tokens) in report.hourly where hour >= start {
            days[calendar.startOfDay(for: Date(timeIntervalSince1970: Double(hour) * 3600)), default: 0] += tokens
        }
        report.busiestDay = days.max { ($0.value, $1.key) < ($1.value, $0.key) }.map { ($0.key, $0.value) }

        report.unreadable = problems.mapValues { reasons in
            reasons.sorted { $0.key < $1.key }
                .map { "\($1) conversation\($1 == 1 ? "" : "s") \($0)" }.joined(separator: ", ")
        }.merging(failures.filter { agent == nil || $0.key == agent }) { "\($0), \($1)" }
        return report
    }

    /// One conversation with its subagents, read now.
    nonisolated static func conversation(
        kind: AgentKind, id: String, folder: String, in environment: AgentEnvironment
    ) throws -> (count: TokenCount, models: [String]) {
        guard let agent = Agents.adapter(for: kind), agent.isValidId(id) else { return (TokenCount(), []) }
        let requests = try agent.usage(id: id, folder: folder, in: environment).flatMap(\.requests)
        return (requests.reduce(TokenCount()) { $0 + $1.count }, Set(requests.map(\.model)).sorted())
    }

    // MARK: - Small things

    private static func hour(_ date: Date) -> Int { Int((date.timeIntervalSince1970 / 3600).rounded(.down)) }

    /// SQLite writes to a second file first.
    private static func stamp(_ path: String) -> String? {
        guard let stamp = JSONLines.stamp(path) else { return nil }
        return path.hasSuffix(".db") ? stamp + "+" + (JSONLines.stamp(path + "-wal") ?? "") : stamp
    }

    /// A number for the last bytes before `place`, where a line ended.
    private static func ending(_ path: String, at place: Int) -> UInt64? {
        guard place > 0, let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        let count = min(place, 256)
        guard (try? file.seek(toOffset: UInt64(place - count))) != nil,
              let bytes = try? file.read(upToCount: count), bytes.count == count else { return nil }
        return number(bytes)
    }

    private static func number(_ text: String) -> UInt64 { number(text.utf8) }

    /// FNV-1a. Swift's own hashes differ each time the app runs.
    private static func number(_ bytes: some Sequence<UInt8>) -> UInt64 {
        bytes.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
    }

    private static func numbers(_ data: Data) -> [UInt64] {
        data.withUnsafeBytes { bytes in
            (0..<bytes.count / 8).map { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
        }
    }
}
