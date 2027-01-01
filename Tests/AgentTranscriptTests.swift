import Testing
import Foundation
@testable import Canopy

/// Every agent saves its conversations in its own way, and changes that way
/// without notice. The transcript shows what was said, or says it cannot.
@Suite("Agent transcripts")
struct AgentTranscriptTests {
    private func texts(_ messages: [TranscriptMessage], _ role: TranscriptMessage.Role) -> [String] {
        messages.filter { $0.role == role }.flatMap(\.blocks).compactMap {
            if case .text(let text) = $0 { return text }
            return nil
        }
    }

    private func commands(_ messages: [TranscriptMessage]) -> [String] {
        messages.flatMap(\.blocks).compactMap {
            if case .toolUse(_, let hint) = $0 { return hint }
            return nil
        }
    }

    private func results(_ messages: [TranscriptMessage]) -> [String] {
        messages.flatMap(\.blocks).compactMap {
            if case .toolResult(let text) = $0 { return text }
            return nil
        }
    }

    @Test(arguments: AgentKind.all) func sampleConversationReadsTheSame(kind: AgentKind) async throws {
        try await withAgentHome { home in
            let messages = try await AgentSample(kind, in: home).read()
            #expect(messages.first?.role == .user)
            #expect(texts(messages, .user).first == "use a tool")
            #expect(commands(messages) == ["echo tool-ran > made-by-tool.txt && cat made-by-tool.txt"])
            // Codex's sample ran in a sandbox that refused the command.
            #expect(results(messages).first?.contains(kind == .codex ? "denied" : "tool-ran") == true)
            #expect(texts(messages, .assistant).last == "ALL DONE after the tool.")
            #expect(Set(messages.map(\.id)).count == messages.count, "rows are told apart by id")
            #expect(try await AgentSample(kind, in: home + "/again").read() == messages, "ids stay the same")
        }
    }

    @Test func codexHidesItsOwnInstructions() async throws {
        try await withAgentHome { home in
            let all = String(describing: try await AgentSample(.codex, in: home).read())
            #expect(!all.contains("environment_context") && !all.contains("skills_instructions"))
        }
    }

    /// A kind of step this version has never seen is named, not skipped.
    @Test func codexNamesStepsItDoesNotKnow() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            func item(_ json: String) -> String {
                #"{"type":"event_msg","payload":{"type":"item_completed","item":\#(json)}}"# + "\n"
            }
            try sample.append((
                item(#"{"type":"FileChange","id":"1","changes":{"/work/a.swift":{"type":"add","content":"x"}},"status":"completed"}"#)
                + item(#"{"type":"McpToolCall","id":"2","server":"docs","tool":"search","arguments":{"query":"swift"}}"#)
                + item(#"{"type":"Reasoning","id":"3","summary":["secret"]}"#)
                + item(#"{"type":"HologramShown","id":"4"}"#)).utf8)
            let shown = try await sample.read().flatMap(\.blocks).suffix(3)
            #expect(Array(shown) == [
                .toolUse(name: "FileChange", hint: "/work/a.swift"),
                .toolUse(name: "docs.search", hint: "swift"),
                .toolUse(name: "HologramShown", hint: ""),
            ])
        }
    }

    @Test func packedCodexConversationSaysSo() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.codex, in: home)
            try FileManager.default.moveItem(atPath: sample.path, toPath: sample.path + ".zst")
            let error = await #expect(throws: UnreadableTranscript.self) { try await sample.read() }
            #expect(error?.reason.contains("packed") == true)
        }
    }

    /// Vibe saves a snapshot now and then, and the rest in a journal.
    @Test func vibeShowsWhatCameAfterItsSnapshot() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.vibe, in: home)
            let complete = try await sample.read()
            #expect(texts(complete, .user) == ["use a tool", "second question"])

            let current = sample.path + "/CURRENT"
            let text = try String(contentsOfFile: current, encoding: .utf8)
                .replacing("0000000000000028", with: "0000000000000020")
                .replacing(#""snapshot_sequence":28"#, with: #""snapshot_sequence":20"#)
            try text.write(toFile: current, atomically: true, encoding: .utf8)
            #expect(try await sample.read() == complete)
        }
    }

    /// The snapshot already has what the journal recorded before it, in its
    /// final form. Reading that again would bring back what has changed since.
    @Test func vibeDoesNotRepeatWhatItsSnapshotHas() async throws {
        func record(_ sequence: Int, _ text: String) -> Data {
            let entry = #"{"id":"\#(text)","type":"message","role":"user","content":[{"type":"text","text":"\#(text)"}]}"#
            return Data((#"{"sequence":\#(sequence),"payload":{"kind":"projection_delta","delta":[{"op":"append_entry","entry":\#(entry)}]}}"# + "\n").utf8)
        }
        try await withAgentHome { home in
            let sample = try AgentSample(.vibe, in: home)
            let complete = try await sample.read()
            let journal = sample.path + "/journal/0000000000000029.jsonl"
            try sample.append(record(28, "before"), to: journal)
            #expect(try await sample.read() == complete)
            try sample.append(record(29, "after"), to: journal)
            #expect(texts(try await sample.read(), .user).last == "after")
        }
    }

    /// In Pi you can go back and ask something else. What was left behind stays
    /// in the file.
    @Test func piLeavesOutAbandonedBranches() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.pi, in: home)
            // Another question after the first answer's parent, "use a tool".
            try sample.append(Data((#"""
            {"type":"message","id":"new1","parentId":"5f9a3483","message":{"role":"user","content":"other question"}}
            {"type":"message","id":"new2","parentId":"new1","message":{"role":"assistant","content":[{"type":"text","text":"other answer"}]}}
            """# + "\n").utf8))
            let messages = try await sample.read()
            #expect(texts(messages, .user) == ["other question"])
            #expect(texts(messages, .assistant) == ["other answer"])
        }
    }

    /// An empty transcript would say that nothing was said.
    @Test(arguments: AgentKind.all) func unknownFormatIsAnErrorNotEmpty(kind: AgentKind) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let new = #"{"new":"format"}"# + "\n"
            switch kind {
            case .vibe: try new.write(toFile: sample.path + "/CURRENT", atomically: true, encoding: .utf8)
            case .opencode: try AgentSample.run("ALTER TABLE session_message RENAME TO entries", in: sample.path)
            default: try new.write(toFile: sample.path, atomically: true, encoding: .utf8)
            }
            await #expect(throws: UnreadableTranscript.self) { try await sample.read() }
        }
    }

    /// Claude's lines still have a type, but none that Canopy knows.
    @Test func claudeTurnsOfAnUnknownTypeAreAnError() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.claude, in: home)
            try String(contentsOfFile: sample.path, encoding: .utf8)
                .replacing(#""type":"assistant""#, with: #""type":"answer""#).replacing(#""type":"user""#, with: #""type":"question""#)
                .write(toFile: sample.path, atomically: true, encoding: .utf8)
            await #expect(throws: UnreadableTranscript.self) { try await sample.read() }
            // Before the first question there is nothing to show, and no error.
            try (#"{"type":"mode","mode":"normal"}"# + "\n" + #"{"type":"user","isMeta":true,"message":{"role":"user","content":"x"}}"# + "\n")
                .write(toFile: sample.path, atomically: true, encoding: .utf8)
            #expect(try await sample.read().isEmpty)
        }
    }

    /// The same for a conversation in which only the steps have changed.
    @Test func turnsWithoutMessagesAreAnError() async throws {
        try await withAgentHome { home in
            let codex = try AgentSample(.codex, in: home)
            try String(contentsOfFile: codex.path, encoding: .utf8).replacing("item_completed", with: "item_done")
                .write(toFile: codex.path, atomically: true, encoding: .utf8)
            await #expect(throws: UnreadableTranscript.self) { try await codex.read() }

            let openCode = try AgentSample(.opencode, in: home)
            try AgentSample.run("UPDATE session_message SET type = 'v3_' || type", in: openCode.path)
            await #expect(throws: UnreadableTranscript.self) { try await openCode.read() }
        }
    }

    /// Read while the agent is writing: the last line stops inside an "é".
    @Test(arguments: [AgentKind.claude, .codex, .vibe, .pi])
    func cutCharacterDoesNotHideTheTranscript(kind: AgentKind) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let before = try await sample.read()
            let cut = Array(#"{"type":"user","text":"é"#.utf8).dropLast()
            try sample.append(cut, to: kind == .vibe ? sample.path + "/journal/0000000000000029.jsonl" : nil)
            #expect(try await sample.read() == before)
        }
    }

    /// OpenCode also saves what was said apart from the message it belongs to,
    /// which then looks empty. One database can have both.
    @Test func openCodeReadsPartsSavedApart() async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(.opencode, in: home)
            let whole = try await sample.read()
            let before = sample.stamp()
            try AgentSample.run("""
                DROP TABLE IF EXISTS session_part;
                CREATE TABLE session_part (message_id text NOT NULL, session_id text NOT NULL, ordinal integer NOT NULL,
                    type text NOT NULL, call_id text, time_created integer NOT NULL, time_updated integer NOT NULL,
                    data text NOT NULL, PRIMARY KEY(message_id, ordinal));
                INSERT INTO session_part SELECT m.id, m.session_id, p.key, json_extract(p.value, '$.type'), NULL, 1, 1, p.value
                    FROM session_message m, json_each(m.data, '$.content') p WHERE m.type = 'assistant' ORDER BY p.key DESC;
                UPDATE session_message SET data = json_set(data, '$.content', json('[]')) WHERE type = 'assistant';
                """, in: sample.path)
            #expect(try await sample.read() == whole)

            // Text arrives in its part, and the message stays as it was.
            let apart = sample.stamp()
            #expect(apart != before)
            try AgentSample.run("UPDATE session_part SET time_updated = 2 WHERE ordinal = 0", in: sample.path)
            #expect(sample.stamp() != apart)
        }
    }

    /// The sheet reads again when this changes, and only then.
    @Test(arguments: AgentKind.all) func stampChangesWithTheConversation(kind: AgentKind) async throws {
        try await withAgentHome { home in
            let sample = try AgentSample(kind, in: home)
            let first = try #require(sample.stamp())
            _ = try await sample.read()
            #expect(sample.stamp() == first, "reading changes nothing")
            switch kind {
            case .vibe: try sample.append("{}\n".utf8, to: sample.path + "/journal/0000000000000029.jsonl")
            case .opencode: try AgentSample.run("UPDATE session_message SET time_updated = time_updated + 1", in: sample.path)
            default: try sample.append("{}\n".utf8)
            }
            #expect(sample.stamp() != first)

            let missing = kind == .opencode ? "ses_00000000000000000000000000" : UUID().uuidString.lowercased()
            #expect(sample.adapter.transcriptStamp(id: missing, folder: "/work", in: sample.environment) == nil)
        }
    }

    @Test func copiedTextNamesTheAgent() {
        let messages = [TranscriptMessage(id: "1", role: .assistant, blocks: [.text("hi")])]
        #expect(ClaudeTranscriptLoader.plainText(messages: messages, agentName: "Codex") == "## Codex\n\nhi")
    }
}
