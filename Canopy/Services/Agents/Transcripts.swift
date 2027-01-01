import Foundation

/// A conversation that is there but cannot be shown. An empty transcript would
/// say that nothing was said.
struct UnreadableTranscript: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }

    static func newFormat(_ agent: any AgentAdapter) -> UnreadableTranscript {
        UnreadableTranscript(reason: "This version of Canopy can't read the way \(agent.displayName) saved this conversation.")
    }
}

/// Collects messages in the order they first appear. A later one with a known
/// id takes the place of the earlier one.
struct TranscriptBuilder {
    private var all: [TranscriptMessage] = []
    private var places: [String: Int] = [:]

    var messages: [TranscriptMessage] { all.filter { !$0.blocks.isEmpty } }

    mutating func put(_ id: String, _ role: TranscriptMessage.Role, _ blocks: [TranscriptMessage.Block?],
                      model: String? = nil, effort: String? = nil) {
        let message = TranscriptMessage(id: id, role: role, blocks: blocks.compactMap { $0 }, model: model, effort: effort)
        if let place = places[id] {
            all[place] = message
        } else {
            places[id] = all.count
            all.append(message)
        }
    }
}

extension TranscriptMessage.Block {
    static func said(_ text: String?) -> Self? {
        text.flatMap { $0.isEmpty ? nil : .text($0) }
    }

    static func tool(_ name: String, _ input: Any?) -> Self {
        .toolUse(name: name, hint: ClaudeTranscriptLoader.toolHint(from: input as? [String: Any]))
    }

    static func result(_ text: String?) -> Self? {
        text.flatMap { $0.isEmpty ? nil : .toolResult(ClaudeTranscriptLoader.truncated($0, max: ClaudeTranscriptLoader.toolResultMaxLength)) }
    }
}

/// The text in a message's `content`: a string, or parts of which some are text.
func joinedText(_ content: Any?) -> String? {
    if let text = content as? String { return text }
    let parts = (content as? [[String: Any]])?.filter { ($0["type"] as? String)?.lowercased() == "text" }
    return parts?.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
}

// MARK: - Claude

extension ClaudeAdapter {
    private func path(_ id: String, _ folder: String, _ environment: AgentEnvironment) -> String {
        ClaudeTranscriptLoader.sessionFilePath(
            workingDirectory: folder, sessionId: id, claudeFolder: environment.folder(.claude))
    }

    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String? {
        JSONLines.stamp(path(id, folder, environment))
    }

    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage] {
        try ClaudeTranscriptLoader.load(path: path(id, folder, environment))
    }
}

// MARK: - Codex

extension CodexAdapter {
    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String? {
        Self.rollout(id, in: environment).flatMap(JSONLines.stamp)
    }

    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage] {
        guard let path = Self.rollout(id, in: environment) else { return [] }
        guard path.hasSuffix(".jsonl") else {
            throw UnreadableTranscript(reason: "Codex has packed this older conversation, and Canopy can't unpack it.")
        }
        var found = TranscriptBuilder()
        var isKnown = false, hasAnswers = false
        var model: String?, effort: String?
        try JSONLines.forEach(in: path) { line in
            isKnown = isKnown || JSONLines.contains(line, "\"type\":")
            hasAnswers = hasAnswers || JSONLines.contains(line, "\"token_usage_record\"")
            // `response_item` lines hold the same again, with Codex's own
            // instructions written as if the user had said them.
            let isStep = JSONLines.contains(line, "\"item_completed\"")
            guard isStep || JSONLines.contains(line, "\"turn_context\""),
                  let payload = JSONLines.object(line)?["payload"] as? [String: Any] else { return }
            if let item = payload["item"] as? [String: Any] {
                Self.add(item, to: &found, model: model, effort: effort)
            } else if !isStep {
                model = payload["model"] as? String
                effort = payload["effort"] as? String
            }
        }
        let messages = found.messages
        if messages.isEmpty, hasAnswers || !isKnown { throw UnreadableTranscript.newFormat(self) }
        return messages
    }

    private static func add(
        _ item: [String: Any], to found: inout TranscriptBuilder, model: String?, effort: String?
    ) {
        guard let type = item["type"] as? String, let id = item["id"] as? String else { return }
        func step(_ blocks: TranscriptMessage.Block?...) { found.put(id, .assistant, blocks, model: model, effort: effort) }
        switch type {
        case "UserMessage": found.put(id, .user, [.said(joinedText(item["content"]))])
        case "AgentMessage": step(.said(joinedText(item["content"])))
        case "Reasoning": break
        case "CommandExecution":
            // `/bin/zsh -lc <what was asked for>`
            let command = item["command"] as? [String] ?? []
            let asked = command.count == 3 && command[1].hasPrefix("-") ? command[2] : command.joined(separator: " ")
            step(.tool("shell", ["command": asked]), .result(item["aggregated_output"] as? String))
        case "FileChange":
            let files = (item["changes"] as? [String: Any])?.keys.sorted().joined(separator: ", ")
            step(.tool(type, ["path": files ?? ""]))
        case "McpToolCall":
            let name = [item["server"], item["tool"]].compactMap { $0 as? String }.joined(separator: ".")
            step(.tool(name, item["arguments"]), .result(joinedText((item["result"] as? [String: Any])?["content"])))
        default: step(.tool(item["kind"] as? String ?? type, item))
        }
    }
}

// MARK: - Vibe

extension VibeAdapter {
    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String? {
        let root = Self.conversationFolder(id, in: environment)
        guard let current = JSONLines.stamp(root + "/CURRENT") else { return nil }
        let journal = Self.journals(root).last.flatMap { JSONLines.stamp(root + "/journal/" + $0) }
        return current + "+" + (journal ?? "")
    }

    private static func journals(_ root: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root + "/journal")) ?? []).sorted()
    }

    /// A snapshot, `CURRENT` → generation → chunks, and what the journal added
    /// to it since.
    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage] {
        let root = Self.conversationFolder(id, in: environment)
        func json(_ path: String) -> Any? {
            FileManager.default.contents(atPath: root + "/" + path).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }
        guard let current = json("CURRENT") as? [String: Any],
              let generation = current["generation"] as? String, let snapshot = current["snapshot_sequence"] as? Int,
              let manifest = json("generations/\(generation)/manifest.json") as? [String: Any],
              let chunks = (manifest["projection_state"] as? [String: Any])?["chunks"] as? [String]
        else { throw UnreadableTranscript.newFormat(self) }

        var entries: [[String: Any]] = []
        for chunk in chunks {
            guard let part = json("chunks/\(chunk).json") as? [[String: Any]] else { throw UnreadableTranscript.newFormat(self) }
            entries += part
        }
        let segment = (manifest["recovery_journal_segment"] as? [String: Any])?["path"] as? String ?? ""
        let first = (segment as NSString).lastPathComponent
        for journal in Self.journals(root) where journal >= first {
            try JSONLines.forEach(in: root + "/journal/" + journal) { line in
                guard JSONLines.contains(line, "\"projection_delta\""), let record = JSONLines.object(line),
                      (record["sequence"] as? Int ?? 0) > snapshot,
                      let delta = (record["payload"] as? [String: Any])?["delta"] as? [[String: Any]] else { return }
                entries += delta.compactMap { $0["entry"] as? [String: Any] }
            }
        }

        var found = TranscriptBuilder()
        for entry in entries { Self.add(entry, to: &found) }
        let messages = found.messages
        if messages.isEmpty, !entries.isEmpty { throw UnreadableTranscript.newFormat(self) }
        return messages
    }

    private static func add(_ entry: [String: Any], to found: inout TranscriptBuilder) {
        guard let id = entry["id"] as? String else { return }
        if let role = (entry["role"] as? String).flatMap(TranscriptMessage.Role.init) {
            found.put(id, role, [.said(joinedText(entry["content"]))])
        } else if let detail = entry["detail"] as? [String: Any], let name = detail["toolName"] as? String {
            let output = (entry["state"] as? [String: Any])?["output"] as? [String: Any]
            let printed = output?["structured_content"] as? [String: Any]
            let text = [joinedText(output?["content"]), printed?["stdout"] as? String, printed?["stderr"] as? String]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            found.put(id, .assistant, [.tool(name, detail["input"]), .result(text)])
        }
    }
}

// MARK: - Pi

extension PiAdapter {
    private func path(_ id: String, _ folder: String, _ environment: AgentEnvironment) -> String? {
        Self.conversations(in: SandboxBackend.realResolvedPath(folder), environment)
            .first { $0.lastPathComponent.hasSuffix("_\(id).jsonl") }?.path
    }

    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String? {
        path(id, folder, environment).flatMap(JSONLines.stamp)
    }

    /// A tree: going back to an earlier message leaves what followed it in the
    /// file. The current branch is the one that leads to the last entry.
    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage] {
        guard let path = path(id, folder, environment) else { return [] }
        var entries: [String: [String: Any]] = [:]
        var last: String?
        var isKnown = false
        try JSONLines.forEach(in: path) { line in
            guard let entry = JSONLines.object(line), let type = entry["type"] as? String else { return }
            isKnown = true
            guard type != "session", let id = entry["id"] as? String else { return }
            entries[id] = entry
            last = id
        }
        guard isKnown else { throw UnreadableTranscript.newFormat(self) }

        var branch: [(String, [String: Any])] = []
        // Taken out as it is visited, so a loop in the file ends.
        while let id = last, let entry = entries.removeValue(forKey: id) {
            if let message = entry["message"] as? [String: Any] { branch.append((id, message)) }
            last = entry["parentId"] as? String
        }
        var found = TranscriptBuilder()
        for (id, message) in branch.reversed() { Self.add(id, message, to: &found) }
        let messages = found.messages
        if messages.isEmpty, branch.contains(where: { $0.1["role"] as? String != "system" }) {
            throw UnreadableTranscript.newFormat(self)
        }
        return messages
    }

    private static func add(_ id: String, _ message: [String: Any], to found: inout TranscriptBuilder) {
        let text = joinedText(message["content"])
        switch message["role"] as? String {
        case "user": found.put(id, .user, [.said(text)])
        case "assistant":
            let calls = (message["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "toolCall" } ?? []
            found.put(id, .assistant, [.said(text)] + calls.map { .tool($0["name"] as? String ?? "?", $0["arguments"]) },
                         model: message["model"] as? String)
        case "toolResult": found.put(id, .assistant, [.result(text)])
        // `!command`, which the user runs without asking the model.
        case "bashExecution": found.put(id, .user, [.tool("bash", message), .result(message["output"] as? String)])
        default: break
        }
    }
}

// MARK: - OpenCode

extension OpenCodeAdapter {
    static func database(in environment: AgentEnvironment) -> String {
        (environment.folder(.opencode) as NSString).appendingPathComponent("opencode.db")
    }

    /// Read from its database and not with `opencode session export`, which
    /// starts a server each time, of whatever version is installed today.
    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String? {
        let path = Self.database(in: environment)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        do {
            let file = try SQLiteFile(path)
            func stamp(_ table: String) throws -> String? {
                let row = try file.rows("SELECT count(*), max(time_updated) FROM \(table) WHERE session_id = ?", [id]).first
                return row?[1].map { "\(row?[0] ?? "")-\($0)" }
            }
            guard let messages = try stamp("session_message") else { return nil }
            return try Self.savesParts(file) ? "\(messages)/\(stamp("session_part") ?? "")" : messages
        } catch { return "unreadable" }
    }

    /// Newer versions have a table for what was said, apart from the messages.
    private static func savesParts(_ file: SQLiteFile) throws -> Bool {
        try !file.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'session_part'").isEmpty
    }

    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage] {
        func object(_ text: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        let rows: [[String?]]
        var partsOf: [String: [[String: Any]]] = [:]
        do {
            let file = try SQLiteFile(Self.database(in: environment))
            // Messages first: what arrives in between belongs to one not listed yet.
            rows = try file.rows("SELECT id, type, data FROM session_message WHERE session_id = ? ORDER BY seq", [id])
            if try Self.savesParts(file) {
                for row in try file.rows("SELECT message_id, data FROM session_part WHERE session_id = ? ORDER BY ordinal", [id]) {
                    if let message = row[0], let part = row[1].flatMap(object) { partsOf[message, default: []].append(part) }
                }
            }
        } catch let failure as SQLiteFile.Failure {
            NSLog("Canopy: cannot read OpenCode's database: %@", failure.message)
            throw UnreadableTranscript.newFormat(self)
        }
        var found = TranscriptBuilder()
        for case let (id?, type?, text?) in rows.map({ ($0[0], $0[1], $0[2]) }) {
            guard let data = object(text) else { continue }
            switch type {
            case "user": found.put(id, .user, [.said(data["text"] as? String)])
            case "assistant":
                let inside = data["content"] as? [[String: Any]] ?? []
                let parts = inside.isEmpty ? partsOf[id] ?? [] : inside
                found.put(id, .assistant, parts.flatMap { part -> [TranscriptMessage.Block?] in
                    switch part["type"] as? String {
                    case "text": return [.said(part["text"] as? String)]
                    case "tool":
                        let state = part["state"] as? [String: Any]
                        return [.tool(part["name"] as? String ?? "?", state?["input"]), .result(joinedText(state?["content"]))]
                    default: return []
                    }
                }, model: (data["model"] as? [String: Any])?["id"] as? String)
            default: break
            }
        }
        let messages = found.messages
        if messages.isEmpty, !rows.isEmpty { throw UnreadableTranscript.newFormat(self) }
        return messages
    }
}
