import Foundation
import os
import SQLite3
import Testing
@testable import Canopy

/// Tokens are counted the same way for every agent, each request once.
@Suite("Usage") struct UsageTests {
    private var fm: FileManager { .default }
    private var paris: Calendar { calendar("Europe/Paris") }

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func date(_ text: String) -> Date { ClaudeSessionFinder.parseTimestamp(text)! }

    private func service(_ home: String) -> UsageService { UsageService(cachePath: home + "/config/v2/usage-cache.json") }

    private func report(
        _ home: String, _ agent: AgentKind? = nil, _ period: UsagePeriod = .all,
        now: String = "2027-01-01T20:00:00Z", calendar: Calendar? = nil
    ) async -> UsageReport {
        let service = service(home)
        await service.refresh(in: AgentEnvironment(home: home))
        return await service.report(agent: agent, period: period, now: date(now), calendar: calendar ?? paris)
    }

    private func write(_ text: String, to path: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func claudeFile(_ home: String, _ name: String = "a") -> String { home + "/.claude/projects/-work/\(name).jsonl" }

    private func claude(
        _ id: String?, at time: String = "2027-01-01T10:00:00.000Z", model: String = "claude-opus-5-6",
        input: Int = 0, write: Int = 0, read: Int = 0, output: Int = 0
    ) -> String {
        let name = id.map { #""id":"\#($0)","# } ?? ""
        return #"{"type":"assistant","timestamp":"\#(time)","message":{\#(name)"model":"\#(model)","usage":{"input_tokens":\#(input),"cache_creation_input_tokens":\#(write),"cache_read_input_tokens":\#(read),"output_tokens":\#(output)}}}"# + "\n"
    }

    // MARK: - What is counted

    /// Every provider names and nests these differently. The same requests
    /// went to each agent, so the same numbers must come out.
    @Test(arguments: AgentKind.all) func everyAgentCountsTheSameRequestTheSame(kind: AgentKind) async throws {
        try await withAgentHome { home in
            _ = try AgentSample(kind, in: home)
            let report = await report(home)
            let requests = kind == .vibe ? 3 : 2
            #expect(report.total == TokenCount(input: 400 * requests, cacheWrite: 0, cacheRead: 600 * requests, output: 50 * requests))
            #expect(report.total.used == 450 * requests)
            #expect(report.byAgent.map(\.agent) == [kind])
            #expect(report.byModel.map(\.model) == [kind == .vibe ? "Fake" : "Fake-model"])
            #expect(report.sessions == 1)
            #expect(report.unreadable.isEmpty)
            #expect(report.hourly.values.reduce(0, +) == 450 * requests)
        }
    }

    /// Claude Code writes a line for each part of an answer, all with the usage
    /// of the whole. Adding them up showed three times what was used.
    @Test func repeatedClaudeLinesCountOnce() async throws {
        try await withAgentHome { home in
            try write(claude("m1", input: 5, output: 1) + claude("m1", input: 5, output: 20) + claude("m1", input: 5, output: 50),
                      to: claudeFile(home))
            #expect(await report(home).total == TokenCount(input: 5, cacheWrite: 0, cacheRead: 0, output: 50))
        }
    }

    @Test func subagentsAreCountedAndNamed() async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            try write(claude("m2", output: 30), to: home + "/.claude/projects/-work/a/subagents/agent-1.jsonl")
            try write(claude("m3", output: 5), to: home + "/.claude/projects/-work/a/subagents/workflows/w1/agent-2.jsonl")
            let report = await report(home)
            #expect(report.total.used == 45)
            #expect(report.subagentTokens == [.claude: 35])
            #expect(report.sessions == 1, "a subagent is not a session of its own")
        }
    }

    /// A Pi fork starts with a copy of the conversation, requests included.
    @Test func aForkAddsOnlyItsOwnRequests() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.pi, in: home)
            let copy = (sample.path as NSString).deletingLastPathComponent + "/2027-01-01T12-00-00-000Z_\(UUID().uuidString.lowercased()).jsonl"
            try fm.copyItem(atPath: sample.path, toPath: copy)
            let handle = try #require(FileHandle(forWritingAtPath: copy))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((#"{"type":"message","id":"n1","timestamp":"2027-01-01T12:00:00.000Z","message":{"role":"assistant","model":"fake-model","responseId":"new","usage":{"input":1,"output":2,"cacheRead":3,"cacheWrite":4}}}"# + "\n").utf8))
            try handle.close()
            let report = await report(home)
            #expect(report.total.used == 900 + 7)
            #expect(report.sessions == 2)
        }
    }

    private static let odd: [(String, String, Int)] = {
        func line(_ rest: String) -> String { #"{"type":"assistant","# + rest + "}\n" }
        let time = #""timestamp":"2027-01-01T10:00:00Z","#
        let nine = #""message":{"model":"m","usage":{"input_tokens":0,"output_tokens":9}}"#
        var odd: [(String, String, Int)] = []
        odd.append(("a line that is not JSON", "nonsense\n", 0))
        odd.append(("no requests", #"{"type":"user","message":{"role":"user","content":"hello"}}"# + "\n", 0))
        odd.append(("the words in something the user said", #"{"type":"user","timestamp":"2027-01-01T10:00:00Z","message":{"usage":{"output_tokens":9},"content":"\"type\":\"assistant\""}}"# + "\n", 0))
        odd.append(("an entry of another kind", #"{"type":"progress","for":"assistant","# + time + nine + "}\n", 0))
        odd.append(("no time", line(nine), 0))
        odd.append(("a time that is not one", line(#""timestamp":"soon","# + nine), 0))
        odd.append(("no usage", line(time + #""message":{"model":"m"}"#), 0))
        odd.append(("an error shown as an answer", line(time + #""message":{"model":"<synthetic>","usage":{"output_tokens":9}}"#), 0))
        odd.append(("numbers that are not", line(time + #""message":{"model":"m","usage":{"output_tokens":"9","input_tokens":null}}"#), 0))
        odd.append(("numbers nobody can use", String(repeating: line(time + #""message":{"model":"m","usage":{"output_tokens":9223372036854775807,"input_tokens":-9223372036854775808}}"#), count: 2), 0))
        odd.append(("a time nobody lives in", line(#""timestamp":"9999-01-01T00:00:00Z","# + nine), 0))
        // Half a count would be wrong, and nobody would see it.
        odd.append(("only some of the numbers", line(time + #""message":{"model":"m","usage":{"output_tokens":9}}"#), 0))
        odd.append(("a time in another zone", line(#""timestamp":"2027-01-01T12:00:00.000+02:00","# + nine), 9))
        odd.append(("no line end", String(line(time + nine).dropLast()), 9))
        odd.append(("Windows line ends", line(time + nine).replacing("\n", with: "\r\n"), 9))
        return odd
    }()

    @Test(arguments: odd) func oddLines(name: String, line: String, used: Int) async throws {
        try await withAgentHome { home in
            try write(line, to: claudeFile(home))
            #expect(await report(home).total.used == used, "\(name)")
            // And a good request after it is still counted.
            try write(line + "\n" + claude("m1", output: 100), to: claudeFile(home))
            #expect(await report(home).total.used == used + 100, "\(name)")
        }
    }

    /// Lines without an id are separate requests, not one.
    @Test func requestsWithoutAnIdAreNotMerged() async throws {
        try await withAgentHome { home in
            try write(claude(nil, output: 10) + claude(nil, output: 10), to: claudeFile(home))
            #expect(await report(home).total.used == 20)
        }
    }

    // MARK: - When

    @Test func periods() async throws {
        try await withAgentHome { home in
            // Friday 1 January 2027. The 12 weeks start on Monday 12 October.
            try write(claude("m1", at: "2027-01-01T10:00:00Z", output: 1), to: claudeFile(home, "today"))
            try write(claude("m2", at: "2026-12-25T23:30:00Z", output: 10), to: claudeFile(home, "sixDaysAgo"))
            try write(claude("m3", at: "2026-12-25T22:30:00Z", output: 100), to: claudeFile(home, "sevenDaysAgo"))
            try write(claude("m4", at: "2026-10-11T22:00:00Z", output: 1_000), to: claudeFile(home, "firstMonday"))
            try write(claude("m5", at: "2026-10-11T21:00:00Z", output: 10_000), to: claudeFile(home, "sundayBefore"))
            let week = await report(home, period: .week)
            #expect(week.total.used == 11)
            #expect(week.sessions == 2)
            let weeks = await report(home, period: .twelveWeeks)
            #expect(weeks.total.used == 1_111)
            #expect(weeks.sessions == 4)
            #expect(weeks.recentSessions == 2)
            #expect(weeks.busiestDay?.tokens == 1_000)
            let all = await report(home, period: .all)
            #expect(all.total.used == 11_111)
            #expect(all.sessions == 5)
        }
    }

    private func report(_ home: String, period: UsagePeriod) async -> UsageReport { await report(home, nil, period) }

    /// The cache has hours since 1970, so travelling changes the days but not
    /// the sums.
    @Test func timeZoneChangeKeepsTheTotals() async throws {
        try await withAgentHome { home in
            try write(claude("m1", at: "2027-01-01T20:00:00Z", output: 7), to: claudeFile(home))
            let service = service(home)
            await service.refresh(in: AgentEnvironment(home: home))
            let now = date("2027-01-02T12:00:00Z")
            let inParis = await service.report(agent: nil, period: .twelveWeeks, now: now, calendar: paris)
            let inTokyo = await service.report(agent: nil, period: .twelveWeeks, now: now, calendar: calendar("Asia/Tokyo"))
            #expect(inParis.total == inTokyo.total)
            #expect(inParis.total.used == 7)
            #expect(inParis.busiestDay?.day == date("2026-12-31T23:00:00Z"))
            #expect(inTokyo.busiestDay?.day == date("2027-01-01T15:00:00Z"))
        }
    }

    private func setVibe(_ sample: AgentSample, total: Int, at time: String) throws {
        let path = sample.path + "/listing-summary.json"
        var summary = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        var entry = try #require(summary["entry"] as? [String: Any])
        var session = try #require(entry["session"] as? [String: Any])
        session["tokenUsage"] = ["inputTokens": 0, "outputTokens": total, "totalTokens": total, "cachedInputTokens": 0]
        session["updatedAt"] = date(time).timeIntervalSince1970 * 1000
        entry["session"] = session
        summary["entry"] = entry
        try JSONSerialization.data(withJSONObject: summary).write(to: URL(fileURLWithPath: path))
    }

    /// Vibe saves one total per conversation, so what is new is put where the
    /// conversation is now, and what was there stays where it was.
    @Test func vibeGrowthGoesToItsOwnHour() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.vibe, in: home)
            try setVibe(sample, total: 100, at: "2027-01-01T10:00:00Z")
            _ = await report(home)
            try setVibe(sample, total: 160, at: "2027-01-01T15:00:00Z")
            let hour = Int(date("2027-01-01T10:00:00Z").timeIntervalSince1970) / 3600
            #expect(await report(home).hourly == [hour: 100, hour + 5: 60])
            // A conversation that starts over, under the same id.
            try setVibe(sample, total: 20, at: "2027-01-01T16:00:00Z")
            #expect(await report(home).hourly == [hour + 6: 20])
        }
    }

    /// The heatmap shows what the tiles add up, also when the clocks change:
    /// on 25 October, Paris has the hour from 2 to 3 twice.
    @Test func heatmapHasEveryHour() async throws {
        try await withAgentHome { home in
            try write(claude("m1", at: "2026-10-25T00:30:00Z", output: 1) + claude("m2", at: "2026-10-25T01:30:00Z", output: 10)
                      + claude("m3", at: "2026-10-11T22:00:00Z", output: 100) + claude("m4", at: "2027-01-01T19:59:00Z", output: 1_000)
                      + claude("m5", at: "2026-10-11T21:59:00Z", output: 10_000), to: claudeFile(home))
            let report = await report(home, period: .twelveWeeks)
            let now = date("2027-01-01T20:00:00Z")
            let days = report.days(.twelveWeeks, now: now, calendar: paris)
            #expect(days.count == 84)
            #expect(days.allSatisfy { $0.hours.count == 24 })
            #expect(days.flatMap(\.hours).reduce(0, +) == report.total.used)
            #expect(days[0].day == date("2026-10-11T22:00:00Z"))
            #expect(days[0].hours[0] == 100)
            #expect(days[13].hours[2] == 11)
            #expect(days[81].hours[20] == 1_000)

            let week = report.days(.week, now: now, calendar: paris)
            #expect(week.count == 7)
            #expect(week[6].hours[20] == 1_000)
            #expect(report.days(.all, now: now, calendar: paris).count == 84)
        }
    }

    // MARK: - Reading again

    @Test func unchangedFilesAreNotReadAgain() async throws {
        try await withAgentHome { home in
            for kind in AgentKind.all { _ = try AgentSample(kind, in: home) }
            let environment = AgentEnvironment(home: home)
            let first = service(home)
            await first.refresh(in: environment)
            #expect(await first.filesRead == 5)
            let second = service(home)
            await second.refresh(in: environment)
            #expect(await second.filesRead == 0)
            #expect(await second.report(agent: nil, period: .all).total == first.report(agent: nil, period: .all).total)

            try write(claude("m9", output: 1), to: claudeFile(home))
            await second.refresh(in: environment)
            #expect(await second.filesRead == 1)
            #expect(await second.report(agent: nil, period: .all).total.used == 11 * 450 + 1)
        }
    }

    /// Claude Code deletes conversations after 30 days unless told otherwise,
    /// which would empty most of a 12-week view.
    @Test func deletedConversationsStayCounted() async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            _ = await report(home)
            try fm.removeItem(atPath: claudeFile(home))
            let after = await report(home)
            #expect(after.total.used == 10)
            #expect(after.sessions == 1)
        }
    }

    /// A conversation that is written over, or read while it grows, replaces
    /// what was counted for it.
    @Test func changedFileIsNotAddedToItself() async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            _ = await report(home)
            try write(claude("m1", output: 10) + claude("m2", output: 5), to: claudeFile(home))
            #expect(await report(home).total.used == 15)
        }
    }

    /// Codex packs and moves old conversations. They are the same ones.
    @Test func packedCodexConversationsStayCounted() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            #expect(await report(home).total.used == 900)
            try fm.removeItem(atPath: sample.path)
            try write("packed", to: sample.path + ".zst")
            let after = await report(home)
            #expect(after.total.used == 900)
            #expect(after.sessions == 1)
            #expect(after.unreadable.isEmpty)
        }
    }

    private func codexRecord(_ id: String, output: Int) -> String {
        #"{"type":"token_usage_record","timestamp":"2027-01-01T13:00:00.000Z","payload":{"response_id":"\#(id)","model":"fake-model","usage":{"input_tokens":0,"output_tokens":\#(output)}}}"# + "\n"
    }

    /// One Codex conversation here is 2 GB and still in use. Only what was
    /// added is read: a change to what was read before goes unnoticed.
    @Test func codexIsReadOnFromWhereItStopped() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            _ = await report(home)
            let text = try String(contentsOfFile: sample.path, encoding: .utf8).replacing(#""output_tokens":50"#, with: #""output_tokens":99"#)
            let file = try #require(FileHandle(forWritingAtPath: sample.path))
            try file.write(contentsOf: Data(text.utf8))
            try file.write(contentsOf: Data(codexRecord("new", output: 7).utf8))
            #expect(await report(home).total.used == 907)
            // A line that was not finished when it was read.
            let line = Array(codexRecord("later", output: 1_000).utf8)
            try file.write(contentsOf: Data(line.prefix(60)))
            #expect(await report(home).total.used == 907)
            try file.write(contentsOf: Data(line.dropFirst(60)))
            try file.close()
            let after = await report(home)
            #expect(after.total.used == 1_907)
            #expect(after.sessions == 1)
        }
    }

    /// The last line can be read before its end is written, and then again.
    @Test func codexRecordWithoutAnIdCountsOnce() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            let file = try #require(FileHandle(forWritingAtPath: sample.path))
            try file.seekToEnd()
            let line = codexRecord("x", output: 7).replacing(#""response_id":"x","#, with: "").dropLast()
            try file.write(contentsOf: Data(line.utf8))
            #expect(await report(home).total.used == 907)
            try file.write(contentsOf: Data(("\n" + codexRecord("new", output: 1)).utf8))
            try file.close()
            #expect(await report(home).total.used == 908)
        }
    }

    /// Unless it is another file now, even a longer one.
    @Test func codexFileWrittenOverIsReadWhole() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            _ = await report(home)
            let old = try Data(contentsOf: URL(fileURLWithPath: sample.path)).count
            let file = try #require(FileHandle(forWritingAtPath: sample.path))
            try file.write(contentsOf: Data((codexRecord("other", output: 3) + String(repeating: "{}\n", count: old)).utf8))
            try file.close()
            #expect(await report(home).total.used == 3)
        }
    }

    /// What another version of Canopy counted may mean something else.
    @Test func cacheOfAnotherVersionIsNotUsed() async throws {
        try await withAgentHome { home in
            let cache = home + "/config/v2/usage-cache.json"
            try write(claude("m1", output: 10), to: claudeFile(home))
            _ = await report(home)
            let saved = try String(contentsOfFile: cache, encoding: .utf8)
            try write(saved.replacing(#""output":10"#, with: #""output":99"#), to: cache)
            #expect(await report(home).total.used == 99, "the same version is used as it is")
            try write(saved.replacing(#""output":10"#, with: #""output":99"#).replacing(#""version":1"#, with: #""version":0"#), to: cache)
            #expect(await report(home).total.used == 10)
        }
    }

    @Test(arguments: ["nonsense", #"{"version":0,"entries":{"x":1}}"#, ""]) func badCacheStartsOver(text: String) async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            try write(text, to: home + "/config/v2/usage-cache.json")
            #expect(await report(home).total.used == 10)
            let again = service(home)
            await again.refresh(in: AgentEnvironment(home: home))
            #expect(await again.filesRead == 0, "and is written again")
        }
    }

    @Test func refreshesAtTheSameTimeCountOnce() async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            let service = service(home)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { await service.refresh(in: AgentEnvironment(home: home)) } }
            }
            #expect(await service.report(agent: nil, period: .all).total.used == 10)
        }
    }

    // MARK: - What cannot be counted is said

    /// Opening a pipe waits for someone to write to it. A sandboxed agent can
    /// make one in a folder that is shared with it.
    @Test(.timeLimit(.minutes(1))) func aPipeDoesNotStopTheCount() async throws {
        try await withAgentHome { home in
            try write(claude("m1", output: 10), to: claudeFile(home))
            #expect(mkfifo(claudeFile(home, "pipe"), 0o600) == 0)
            #expect(await report(home).total.used == 10)
        }
    }

    @Test func aLineWithoutAnEndIsGivenUp() async throws {
        try await withAgentHome { home in
            try write(String(repeating: "x", count: 5_000_000) + "\n", to: home + "/long")
            #expect(throws: CocoaError.self) { try JSONLines.forEach(in: home + "/long", lineLimit: 1 << 20) { _ in } }
            try JSONLines.forEach(in: home + "/long") { #expect($0.count == 5_000_000) }
        }
    }

    /// What this hangs on without the check is `open`, so it runs on its own.
    @Test func linesAreReadFromFilesOnly() async throws {
        try await withAgentHome { home in
            let pipe = home + "/pipe"
            #expect(mkfifo(pipe, 0o600) == 0)
            let done = OSAllocatedUnfairLock(initialState: false)
            Thread.detachNewThread { try? JSONLines.forEach(in: pipe) { _ in }; done.withLock { $0 = true } }
            for _ in 0..<100 where !done.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
            #expect(done.withLock { $0 })
        }
    }

    @Test func unknownFormatIsAnErrorNotEmpty() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.opencode, in: home)
            try AgentSample.run("ALTER TABLE session_message RENAME TO entries", in: sample.path)
            let report = await report(home)
            #expect(report.unreadable[.opencode] != nil)
            #expect(report.total.used == 0)
        }
    }

    /// An update changed the whole file, or only what the counts are called.
    /// Zero would look as if nothing had been used.
    @Test(arguments: AgentKind.all, [false, true]) func unknownCountsAreNotZero(kind: AgentKind, onlyTheirNames: Bool) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let file = kind == .vibe ? sample.path + "/listing-summary.json" : sample.path
            if kind == .opencode {
                try AgentSample.run("UPDATE session_message SET data = replace(data, '\(onlyTheirNames ? "\"input\"" : "\"tokens\"")', '\"other\"')", in: file)
            } else if onlyTheirNames {
                let names = [AgentKind.claude: "input_tokens", .codex: "input_tokens", .vibe: "inputTokens", .pi: "input"]
                try String(contentsOfFile: file, encoding: .utf8).replacing("\"\(try #require(names[kind]))\"", with: "\"other\"")
                    .write(toFile: file, atomically: true, encoding: .utf8)
            } else {
                try (#"{"new":"format","tokens":{"in":1000,"out":50}}"# + "\n").write(toFile: file, atomically: true, encoding: .utf8)
            }
            let report = await report(home)
            #expect(report.unreadable[kind] != nil)
            #expect(report.total.used == 0)
            // The same in Session Info.
            #expect(throws: UncountedUsage.self) {
                try UsageService.conversation(kind: kind, id: sample.id, folder: sample.folder, in: sample.environment)
            }
        }
    }

    /// Really nothing so far: only a question, a file that is being created, an
    /// error of Claude Code's own, or a request that failed.
    @Test(arguments: [
        (AgentKind.claude, #"{"type":"user","message":{"role":"user","content":"hi"}}"#),
        (.claude, #"{"type":"assistant","timestamp":"2027-01-01T12:00:00Z","message":{"role":"assistant","model":"<synthetic>"}}"#),
        (.claude, #"{"type":"api-request-blob","message":{"role":"assistant"}}"#),
        (.claude, #"{"ty"#), (.claude, ""), (.codex, ""), (.pi, ""),
        (.codex, #"{"timestamp":"2027-01-01T12:00:00Z","type":"response_item","payload":{"type":"message","role":"user"}}"#),
        (.pi, #"{"type":"message","message":{"role":"user"}}"#),
        (.vibe, #"{"entry":{"session":{"tokenUsage":null}}}"#),
    ]) func nothingYetIsZero(kind: AgentKind, text: String) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let file = kind == .vibe ? sample.path + "/listing-summary.json" : sample.path
            try text.write(toFile: file, atomically: true, encoding: .utf8)
            #expect(await report(home).unreadable[kind] == nil)
            let usage = try UsageService.conversation(kind: kind, id: sample.id, folder: sample.folder, in: sample.environment)
            #expect(usage.count == TokenCount())
        }
    }

    /// Another program can hold OpenCode's database. What was counted before
    /// stays, and the rest is counted next time.
    @Test func lockedDatabaseDoesNotHang() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.opencode, in: home)
            _ = await report(home)
            var other: OpaquePointer?
            defer { sqlite3_close(other) }
            #expect(sqlite3_open(sample.path, &other) == SQLITE_OK)
            #expect(sqlite3_exec(other, "PRAGMA journal_mode=DELETE; UPDATE session_message SET time_updated = 1; BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
            let start = ContinuousClock.now
            let locked = await report(home)
            #expect(ContinuousClock.now - start < .seconds(2))
            #expect(locked.unreadable[.opencode] != nil)
            #expect(locked.total.used == 900)

            #expect(sqlite3_exec(other, "COMMIT", nil, nil, nil) == SQLITE_OK)
            #expect(await report(home).unreadable.isEmpty)
        }
    }

    /// Codex wrote only running totals at first. Those are named, not left out
    /// in silence, and do not hide the others.
    @Test func olderCodexConversationsAreNamed() async throws {
        try await withAgentHome { home in
            _ = try AgentSample(.codex, in: home)
            try write(#"{"type":"event_msg","timestamp":"2026-01-01T10:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5}}}}"# + "\n",
                      to: home + "/.codex/sessions/2026/01/01/rollout-2026-01-01T10-00-00-\(UUID().uuidString.lowercased()).jsonl")
            let report = await report(home)
            #expect(report.total.used == 900)
            #expect(report.unreadable[.codex]?.contains("1") == true)
            let claudeOnly = await self.report(home, .claude)
            #expect(claudeOnly.unreadable.isEmpty)
        }
    }

    // MARK: - One conversation, for Session Info

    @Test(arguments: AgentKind.all) func oneConversation(kind: AgentKind) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let found = try UsageService.conversation(kind: kind, id: sample.id, folder: sample.folder, in: sample.environment)
            #expect(found.count.used == (kind == .vibe ? 1350 : 900))
            #expect(found.models == [kind == .vibe ? "fake" : "fake-model"])
            let other = kind == .opencode ? "ses_00000000000000000000000000" : UUID().uuidString.lowercased()
            #expect(try UsageService.conversation(kind: kind, id: other, folder: sample.folder, in: sample.environment).count.used == 0)
        }
    }

    // MARK: - In the app

    /// Opening the view counts again, but not each time one looks at it.
    @Test @MainActor func appCountsAgainAfterTwoMinutes() async throws {
        try await withAgentHome { home in
            let state = AppState(configDir: home + "/config")
            state.agentEnvironment = AgentEnvironment(home: home)
            func used() async -> Int { await state.usage.report(agent: nil, period: .all).total.used }
            try write(claude("m1", output: 10), to: claudeFile(home))
            await state.refreshUsage()
            #expect(await used() == 10)
            #expect(fm.fileExists(atPath: home + "/config/v2/usage-cache.json"))
            try write(claude("m2", output: 5), to: claudeFile(home, "b"))
            await state.refreshUsage()
            #expect(await used() == 10)
            await state.refreshUsage(ifOlderThan: 0)
            #expect(await used() == 15)
        }
    }

    @Test @MainActor func usageIsLeftForASessionOrAProject() async throws {
        try await withAgentHome { home in
            let state = AppState(configDir: home + "/config")
            let project = Project(name: "p", repositoryPath: home)
            state.addProject(project)
            state.selectProject(project.id)
            state.selectUsage()
            #expect(state.showUsage)
            #expect(state.selectedProjectId == nil)
            state.selectProject(project.id)
            #expect(!state.showUsage)
            state.createSession(name: "s", directory: home)
            state.selectUsage()
            #expect(state.activeSessionId == nil)
            state.selectSession(state.sessions[0].id)
            #expect(!state.showUsage)
        }
    }

    @Test @MainActor func paletteOpensUsage() async throws {
        try await withAgentHome { home in
            let state = AppState(configDir: home + "/config")
            let found = CommandPaletteItem.filter(CommandPaletteItem.generate(from: state), query: "tokens")
            try #require(found.map(\.title) == ["Usage"])
            found[0].action()
            #expect(state.showUsage)
        }
    }

    // MARK: - Names and numbers

    @Test(arguments: [
        ("claude-opus-5-6", "Opus"), ("claude-opus-4-8", "Opus"), ("claude-fable-5", "Fable"),
        ("claude-haiku-4-5-20251001", "Haiku"), ("claude-opus-5-6[1m]", "Opus"),
        // The version came first in older names.
        ("claude-3-5-sonnet-20241022", "Sonnet"), ("claude-3-opus-20240229", "Opus"),
        // A family that does not exist yet must not join another.
        ("claude-newthing-9", "Newthing"),
        // Through a router, or Bedrock.
        ("anthropic/claude-opus-5.6", "Opus"), ("us.anthropic.claude-sonnet-5-6-v1:0", "Sonnet"),
        ("openai/gpt-6-sol", "GPT-6 Sol"), ("gpt-5.3-codex", "GPT-5.3 Codex"), ("gpt-6", "GPT-6"),
        ("devstral-2", "Devstral-2"), ("mlx-community/Trinity-Mini-4bit", "Trinity-Mini-4bit"), ("llama3.2-3b", "Llama3.2-3b"),
        // Not model names.
        ("unknown", "unknown"), ("", ""), ("<synthetic>", "<synthetic>"), ("claude-5", "claude-5"), ("vendor/", "vendor/"),
    ]) func modelNames(id: String, name: String) {
        #expect(modelFamily(id) == name)
    }

    @Test(arguments: [
        (0, "0"), (850, "850"), (999, "999"), (1_000, "1.0K"), (24_700, "24.7K"), (999_999, "1000.0K"), (1_000_000, "1.0M"), (142_300_000, "142.3M"),
        (1_000_000_000, "1.0G"), (2_500_000_000, "2.5G"), (1_200_000_000_000, "1.2T"), (-5, "-5"),
    ]) func shortNumbers(count: Int, text: String) {
        #expect(abbreviatedTokenCount(count) == text)
    }
}
