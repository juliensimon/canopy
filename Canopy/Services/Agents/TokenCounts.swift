import Foundation

/// A conversation's tokens are there, but not in a form that can be counted.
struct UncountedUsage: Error {
    let reason: String
    static let newFormat = UncountedUsage(reason: "saved in a format this version of Canopy does not know")
}

/// Tells "nothing used yet" from "not understood". Zero for the second would be
/// wrong, and would look right.
private struct Contents {
    var hasLines = false, isKnown = false, hasAnswer = false

    mutating func note(_ line: UnsafeRawBufferPointer) {
        guard !isKnown else { return }
        isKnown = JSONLines.contains(line, "\"type\"")
        // Not for one that is still being written.
        if !isKnown, !hasLines { hasLines = JSONLines.object(line) != nil }
    }

    func check(_ requests: [TokenEvent]) throws {
        if requests.isEmpty, hasAnswer || (hasLines && !isKnown) { throw UncountedUsage.newFormat }
    }
}

/// The counts an agent's answer always has.
private func counts(_ usage: Any?, _ input: String, _ output: String) -> [String: Any]? {
    guard let usage = usage as? [String: Any], usage[input] is NSNumber, usage[output] is NSNumber else { return nil }
    return usage
}

/// Anything can be in these files, and adding up absurd numbers would crash.
private func number(_ value: Any?) -> Int { tokens((value as? NSNumber)?.intValue) }
private func tokens(_ value: Int?) -> Int { value.flatMap { (0...10_000_000_000).contains($0) ? $0 : nil } ?? 0 }

/// Nil for a time that cannot be when a model was used.
private func date(_ time: String?) -> Date? { time.flatMap(ClaudeSessionFinder.parseTimestamp).flatMap(plausible) }
private func date(milliseconds: Double?) -> Date? { milliseconds.flatMap { plausible(Date(timeIntervalSince1970: $0 / 1000)) } }
private func plausible(_ date: Date) -> Date? { (1_600_000_000..<4_000_000_000).contains(date.timeIntervalSince1970) ? date : nil }

private func files(under folder: String, _ isWanted: (String) -> Bool) -> [String] {
    guard let all = FileManager.default.enumerator(atPath: folder) else { return [] }
    return all.compactMap { $0 as? String }.filter(isWanted).map { folder + "/" + $0 }
}

extension AgentAdapter {
    /// Names a file in the cache. The same after the agent has moved it.
    func usageKey(_ file: String) -> String { file }
    /// True when only the total so far is saved, not each request.
    var savesTotals: Bool { false }

    func usage(in file: String, from start: Int) throws -> [ConversationUsage] { try usage(in: file) }

    /// The requests of the conversation `id`.
    func usage(id: String, folder: String, in environment: AgentEnvironment) throws -> [ConversationUsage] {
        try usageFiles(id: id, folder: folder, in: environment).flatMap(usage(in:))
    }
}

extension ClaudeAdapter {
    func usageFiles(in environment: AgentEnvironment) -> [String] {
        files(under: environment.folder(.claude) + "/projects") { $0.hasSuffix(".jsonl") }
    }

    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String] {
        let project = ClaudeSessionFinder.projectDirectory(for: folder, claudeFolder: environment.folder(.claude))
        let main = project + "/\(id).jsonl"
        return (FileManager.default.fileExists(atPath: main) ? [main] : [])
            + files(under: project + "/\(id)/subagents") { $0.hasSuffix(".jsonl") }
    }

    /// A line for each part of an answer, all with the usage of the whole as it
    /// was then. So the largest counts, once.
    func usage(in file: String) throws -> [ConversationUsage] {
        var requests: [TokenEvent] = []
        var places: [String: Int] = [:]
        var contents = Contents()
        try JSONLines.forEach(in: file) { line in
            contents.note(line)
            guard JSONLines.contains(line, "\"assistant\""), !contents.hasAnswer || JSONLines.contains(line, "\"usage\""),
                  let entry = JSONLines.object(line), let message = entry["message"] as? [String: Any] else { return }
            let isAnswer = entry["type"] as? String == "assistant", model = message["model"] as? String
            // Its notes about requests have a role too, but name no model. Its
            // own messages, such as errors, name this one.
            guard isAnswer || (message["role"] as? String == "assistant" && model != nil), model != "<synthetic>" else { return }
            contents.hasAnswer = true
            guard isAnswer, let usage = counts(message["usage"], "input_tokens", "output_tokens"),
                  let date = date(entry["timestamp"] as? String) else { return }
            let count = TokenCount(input: number(usage["input_tokens"]), cacheWrite: number(usage["cache_creation_input_tokens"]),
                                   cacheRead: number(usage["cache_read_input_tokens"]), output: number(usage["output_tokens"]))
            let id = (message["id"] as? String).map { $0 + "|" + (entry["requestId"] as? String ?? "") }
                ?? entry["uuid"] as? String ?? "\(file)#\(requests.count)"
            if let place = places[id] {
                let first = requests[place]
                requests[place] = TokenEvent(id: id, date: first.date, model: first.model, count: first.count.combined(count, max))
            } else {
                places[id] = requests.count
                requests.append(TokenEvent(id: id, date: date, model: model ?? "unknown", count: count))
            }
        }
        try contents.check(requests)
        return [ConversationUsage(key: usageKey(file), isHelper: file.contains("/subagents/"), requests: requests)]
    }
}

extension CodexAdapter {
    func usageFiles(in environment: AgentEnvironment) -> [String] {
        ["/sessions", "/archived_sessions"].flatMap { folder in
            files(under: environment.folder(.codex) + folder) {
                $0.contains("rollout-") && ($0.hasSuffix(".jsonl") || $0.hasSuffix(".jsonl.zst"))
            }
        }
    }

    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String] {
        Self.rollout(id, in: environment).map { [$0] } ?? []
    }

    /// The name has the conversation's id, and stays when it is packed or moved.
    func usageKey(_ file: String) -> String {
        let name = (file as NSString).lastPathComponent
        return "codex:" + (name.hasSuffix(".zst") ? String(name.dropLast(4)) : name)
    }

    func usage(in file: String) throws -> [ConversationUsage] { try usage(in: file, from: 0) }

    /// It only adds lines, each complete in itself, and its files reach 2 GB.
    func usage(in file: String, from start: Int) throws -> [ConversationUsage] {
        guard !file.hasSuffix(".zst") else { throw UncountedUsage(reason: "packed by Codex") }
        var requests: [TokenEvent] = []
        var found: Set<String> = []
        var hasOnlyTotals = false
        var contents = Contents()
        let end = try JSONLines.forEach(in: file, from: start) { line in
            contents.note(line)
            if JSONLines.contains(line, "\"token_count\"") { hasOnlyTotals = true }
            guard JSONLines.contains(line, "\"token_usage_record\""), let entry = JSONLines.object(line),
                  entry["type"] as? String == "token_usage_record" else { return }
            contents.hasAnswer = true
            guard let record = entry["payload"] as? [String: Any],
                  let usage = counts(record["usage"], "input_tokens", "output_tokens"),
                  let time = entry["timestamp"] as? String, let date = date(time) else { return }
            let id = record["response_id"] as? String ?? "\(usageKey(file))#\(time)"
            guard found.insert(id).inserted else { return }
            let read = number(usage["cached_input_tokens"]), write = number(usage["cache_write_input_tokens"])
            requests.append(TokenEvent(
                id: id, date: date, model: record["model"] as? String ?? "unknown",
                count: TokenCount(input: max(0, number(usage["input_tokens"]) - read - write), cacheWrite: write,
                                  cacheRead: read, output: number(usage["output_tokens"]))))
        }
        if start == 0 {
            if requests.isEmpty, hasOnlyTotals { throw UncountedUsage(reason: "saved by another version of Codex") }
            try contents.check(requests)
        }
        return [ConversationUsage(key: usageKey(file), isHelper: Self.isHelper(file), requests: requests, end: end)]
    }
}

extension VibeAdapter {
    var savesTotals: Bool { true }

    func usageFiles(in environment: AgentEnvironment) -> [String] {
        let folder = environment.folder(.vibe) + "/logs/session/unified"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .map { "\(folder)/\($0)/listing-summary.json" }
            .filter(FileManager.default.fileExists(atPath:))
    }

    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String] {
        [Self.conversationFolder(id, in: environment) + "/listing-summary.json"].filter(FileManager.default.fileExists(atPath:))
    }

    func usage(in file: String) throws -> [ConversationUsage] {
        let summary = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String: Any]
        guard let entry = summary?["entry"] as? [String: Any], let session = entry["session"] as? [String: Any] else {
            throw UncountedUsage.newFormat
        }
        var conversation = ConversationUsage(key: usageKey(file), isHelper: session["parentSessionId"] is String, requests: [])
        // Null until the first answer.
        if !(session["tokenUsage"] is NSNull) {
            guard let usage = counts(session["tokenUsage"], "inputTokens", "outputTokens"),
                  let date = date(milliseconds: (session["updatedAt"] as? NSNumber)?.doubleValue)
            else { throw UncountedUsage.newFormat }
            let read = number(usage["cachedInputTokens"])
            conversation.requests = [TokenEvent(
                id: file, date: date,
                model: (entry["metadata"] as? [String: Any])?["active_model"] as? String ?? "unknown",
                count: TokenCount(input: max(0, number(usage["inputTokens"]) - read), cacheRead: read,
                                  output: number(usage["outputTokens"])))]
        }
        return [conversation]
    }
}

extension PiAdapter {
    func usageFiles(in environment: AgentEnvironment) -> [String] {
        files(under: environment.folder(.pi) + "/sessions") { $0.hasSuffix(".jsonl") }
    }

    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String] {
        Self.conversations(in: SandboxBackend.realResolvedPath(folder), environment)
            .map(\.path).filter { $0.hasSuffix("_\(id).jsonl") }
    }

    /// Branches that were left are counted too: their tokens were used.
    func usage(in file: String) throws -> [ConversationUsage] {
        var requests: [TokenEvent] = []
        var contents = Contents()
        try JSONLines.forEach(in: file) { line in
            contents.note(line)
            guard JSONLines.contains(line, "\"assistant\""), let entry = JSONLines.object(line),
                  let message = entry["message"] as? [String: Any], message["role"] as? String == "assistant" else { return }
            contents.hasAnswer = true
            guard let usage = counts(message["usage"], "input", "output"), let time = entry["timestamp"] as? String,
                  let date = date(time) else { return }
            requests.append(TokenEvent(
                // An entry's id is short enough to come up twice.
                id: message["responseId"] as? String ?? "\(entry["id"] as? String ?? "")|\(time)",
                date: date, model: message["model"] as? String ?? "unknown",
                count: TokenCount(input: number(usage["input"]), cacheWrite: number(usage["cacheWrite"]),
                                  cacheRead: number(usage["cacheRead"]), output: number(usage["output"]))))
        }
        try contents.check(requests)
        return [ConversationUsage(key: usageKey(file), requests: requests)]
    }
}

extension OpenCodeAdapter {
    func usageFiles(in environment: AgentEnvironment) -> [String] {
        [Self.database(in: environment)].filter(FileManager.default.fileExists(atPath:))
    }

    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String] { usageFiles(in: environment) }

    func usage(id: String, folder: String, in environment: AgentEnvironment) throws -> [ConversationUsage] {
        try usageFiles(in: environment).flatMap { try usage(in: $0, conversation: id) }
    }

    func usage(in file: String) throws -> [ConversationUsage] { try usage(in: file, conversation: nil) }

    /// One database for all conversations.
    private func usage(in file: String, conversation: String?) throws -> [ConversationUsage] {
        let rows = try SQLiteFile(file).rows("""
            SELECT m.session_id, s.parent_id IS NOT NULL, m.id, m.time_created, json_extract(m.data, '$.model.id'),
                   json_extract(m.data, '$.tokens.input'), json_extract(m.data, '$.tokens.cache.write'),
                   json_extract(m.data, '$.tokens.cache.read'), json_extract(m.data, '$.tokens.output'),
                   json_extract(m.data, '$.tokens.reasoning')
            FROM session_message m JOIN session_v2 s ON s.id = m.session_id
            WHERE m.type = 'assistant' AND (?1 = '' OR s.id = ?1 OR s.parent_id = ?1)
            ORDER BY m.session_id, m.seq
            """, [conversation ?? ""])
        // An answer has these from its start, as zeros.
        if !rows.isEmpty, rows.allSatisfy({ $0[5] == nil || $0[8] == nil }) { throw UncountedUsage.newFormat }
        var found: [ConversationUsage] = []
        for row in rows {
            guard let session = row[0], let id = row[2], let date = date(milliseconds: row[3].flatMap(Double.init)) else { continue }
            func count(_ column: Int) -> Int { tokens(row[column].flatMap(Int.init)) }
            let key = "\(file)#\(session)"
            if found.last?.key != key { found.append(ConversationUsage(key: key, isHelper: row[1] == "1", requests: [])) }
            found[found.count - 1].requests.append(TokenEvent(
                id: id, date: date, model: row[4] ?? "unknown",
                count: TokenCount(input: count(5), cacheWrite: count(6), cacheRead: count(7), output: count(8) + count(9))))
        }
        return found
    }
}
