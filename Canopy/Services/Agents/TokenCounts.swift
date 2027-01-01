import Foundation

/// A conversation's tokens are there, but not in a form that can be counted.
struct UncountedUsage: Error { let reason: String }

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
        try JSONLines.forEach(in: file) { line in
            guard JSONLines.contains(line, "\"assistant\""), JSONLines.contains(line, "\"usage\""),
                  let entry = JSONLines.object(line), entry["type"] as? String == "assistant",
                  let message = entry["message"] as? [String: Any], let usage = message["usage"] as? [String: Any],
                  // Claude Code's own messages, such as errors.
                  message["model"] as? String != "<synthetic>",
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
                requests.append(TokenEvent(id: id, date: date, model: message["model"] as? String ?? "unknown", count: count))
            }
        }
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
        let end = try JSONLines.forEach(in: file, from: start) { line in
            if JSONLines.contains(line, "\"token_count\"") { hasOnlyTotals = true }
            guard JSONLines.contains(line, "\"token_usage_record\""), let entry = JSONLines.object(line),
                  entry["type"] as? String == "token_usage_record",
                  let record = entry["payload"] as? [String: Any], let usage = record["usage"] as? [String: Any],
                  let time = entry["timestamp"] as? String, let date = date(time) else { return }
            let id = record["response_id"] as? String ?? "\(usageKey(file))#\(time)"
            guard found.insert(id).inserted else { return }
            let read = number(usage["cached_input_tokens"]), write = number(usage["cache_write_input_tokens"])
            requests.append(TokenEvent(
                id: id, date: date, model: record["model"] as? String ?? "unknown",
                count: TokenCount(input: max(0, number(usage["input_tokens"]) - read - write), cacheWrite: write,
                                  cacheRead: read, output: number(usage["output_tokens"]))))
        }
        if start == 0, requests.isEmpty, hasOnlyTotals { throw UncountedUsage(reason: "saved by an older Codex") }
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
            throw UncountedUsage(reason: "saved in a format this version of Canopy does not know")
        }
        var conversation = ConversationUsage(key: usageKey(file), isHelper: session["parentSessionId"] is String, requests: [])
        // Null until the first answer.
        if let usage = session["tokenUsage"] as? [String: Any],
           let date = date(milliseconds: (session["updatedAt"] as? NSNumber)?.doubleValue) {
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
        try JSONLines.forEach(in: file) { line in
            guard JSONLines.contains(line, "\"usage\""), let entry = JSONLines.object(line),
                  let message = entry["message"] as? [String: Any], message["role"] as? String == "assistant",
                  let usage = message["usage"] as? [String: Any], let time = entry["timestamp"] as? String,
                  let date = date(time) else { return }
            requests.append(TokenEvent(
                // An entry's id is short enough to come up twice.
                id: message["responseId"] as? String ?? "\(entry["id"] as? String ?? "")|\(time)",
                date: date, model: message["model"] as? String ?? "unknown",
                count: TokenCount(input: number(usage["input"]), cacheWrite: number(usage["cacheWrite"]),
                                  cacheRead: number(usage["cacheRead"]), output: number(usage["output"]))))
        }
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
