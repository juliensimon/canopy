import Testing
import Foundation
import SwiftTerm
@testable import Canopy

/// What the monkey found, made small. Each fails until Canopy is fixed.
@Suite("Monkey findings")
@MainActor
struct MonkeyFindingsTests {
    private let a = "01a2d11d-acdf-7b63-8f69-bb24d54bff62"
    private let b = "01a2d11e-d08e-7da1-95ef-03197583624b"

    private func claudeTab() -> (AppState, UUID, TerminalSession) {
        let state = isolatedAppState()
        state.agentEnvironment = AgentEnvironment(home: "/nowhere")
        state.postSessionNotification = { _, _, _, _ in }
        let session = SessionInfo(name: "s", workingDirectory: "/work", agent: .claude, agentSessionId: a)
        state.sessions = [session]
        let terminal = state.terminalSession(for: session)
        terminal.foreground = { .program(77) }
        _ = terminal.handleStatusPayload(ArraySlice("state=idle:app=claude-code".utf8))
        return (state, session.id, terminal)
    }

    /// A saved prompt is for an agent. With only the shell there, it must not
    /// be run as commands.
    @Test func aPromptIsNotRunByTheShell() async throws {
        let folder = NSTemporaryDirectory() + "canopy-prompt-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let state = isolatedAppState()
        let session = SessionInfo(name: "s", workingDirectory: folder, branchName: "x;>RUN", agent: .codex)
        state.sessions = [session]
        let terminal = state.terminalSession(for: session)
        terminal.environment = { ["HOME=\(folder)", "TERM=xterm-256color", "PATH=/usr/bin:/bin"] }
        terminal.start(frame: CGRect(x: 0, y: 0, width: 600, height: 300)).bellStyle = .none
        defer { state.stopAllSessions() }
        for _ in 0..<200 where terminal.foreground() != .shell { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        state.sendPrompt(SavedPrompt(title: "t", body: "Review the branch {{branch}}"), to: session)
        try await Task.sleep(for: .seconds(1))
        #expect(!FileManager.default.fileExists(atPath: folder + "/RUN"))
        #expect(state.stateProblem?.contains("prompt was not sent") == true)

        // Said next to what was already there, and only once.
        state.stateProblem = "Canopy could not save your tabs."
        state.sendPrompt(SavedPrompt(title: "t", body: "x"), to: session)
        state.sendPrompt(SavedPrompt(title: "t", body: "x"), to: session)
        #expect(state.stateProblem?.components(separatedBy: "\n").count == 2)
        #expect(state.stateProblem?.hasPrefix("Canopy could not save your tabs.") == true)

        // With a program in front it goes there.
        terminal.sendCommand("cat > got")
        for _ in 0..<200 where terminal.foreground() == .shell { try await Task.sleep(for: .milliseconds(20)) }
        state.stateProblem = nil
        state.sendPrompt(SavedPrompt(title: "t", body: "Review the branch {{branch}}"), to: session)
        var got = ""
        for _ in 0..<200 where got.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            got = (try? String(contentsOfFile: folder + "/got", encoding: .utf8)) ?? ""
        }
        #expect(got == "Review the branch x;>RUN\n")
        #expect(state.stateProblem == nil)
    }

    // MARK: - Two in one folder

    private func withFolder(_ body: (AppState, String) async throws -> Void) async throws {
        let dir = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-found-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/work", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = AppState(configDir: dir + "/config")
        state.agentEnvironment = AgentEnvironment(home: dir, executables: [.claude: dir + "/claude"])
        state.openFiles = { _, _ in [] }
        state.fetchClaudeAgents = { nil }
        state.postSessionNotification = { _, _, _, _ in }
        defer { state.stopAllSessions() }
        try await body(state, dir)
    }

    /// The newest conversation of a folder can be one that Claude is in right
    /// now: after a `/clear` Canopy has not heard of yet, or outside Canopy.
    /// That goes for an opened worktree and for a saved tab without an id.
    @Test(arguments: [true, false], [true, false])
    func resumesAGuessOnlyIfNobodyIsInIt(isRestored: Bool, isRunning: Bool) async throws {
        try await withFolder { state, dir in
            let work = dir + "/work", other = ClaudeAgent(cwd: work, sessionId: isRunning ? b.uppercased() : a, startedAt: 1, pid: 77)
            let file = ClaudeTranscriptLoader.sessionFilePath(workingDirectory: work, sessionId: b, claudeFolder: dir + "/.claude")
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try #"{"type":"user","message":{"role":"user","content":"hi"}}"#.write(toFile: file, atomically: true, encoding: .utf8)
            state.fetchClaudeAgents = { [other] }
            let id: UUID
            if isRestored {
                let saved = SessionInfo(name: "s", workingDirectory: work, agent: .claude, sandboxBackend: .off)
                state.sessions = [saved]
                state.saveSessions()
                state.loadSessions()
                id = saved.id
            } else {
                id = state.openWorktreeSession(project: Project(name: "p", repositoryPath: work), worktreePath: work, branch: "main", sandboxBackend: .off)
            }
            #expect(state.sessions.first { $0.id == id }?.agentSessionId == b)
            let terminal = state.terminalSession(for: try #require(state.sessions.first { $0.id == id }))
            terminal.environment = { ["HOME=\(dir)", "TERM=xterm-256color", "PATH=/usr/bin:/bin"] }
            state.startSession(id)
            for _ in 0..<250 where !terminal.getFullText().contains("claude -") { try await Task.sleep(for: .milliseconds(20)) }
            terminal.terminalView?.bellStyle = .none
            try await Task.sleep(for: .milliseconds(200))
            #expect(terminal.getFullText().contains("--session-id") == isRunning)
            #expect(terminal.getFullText().contains("--resume") == !isRunning)
            #expect((state.sessions.first { $0.id == id }?.agentSessionId == b) == !isRunning)
        }
    }

    /// Quitting before the tab was ever shown must not turn a guess into a fact:
    /// the next run would resume it without asking who is in it.
    @Test func aGuessIsSavedOnlyOnceChecked() async throws {
        try await withFolder { state, dir in
            let work = dir + "/work"
            let file = ClaudeTranscriptLoader.sessionFilePath(workingDirectory: work, sessionId: b, claudeFolder: dir + "/.claude")
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try #"{"type":"user","message":{"role":"user","content":"hi"}}"#.write(toFile: file, atomically: true, encoding: .utf8)
            @MainActor func saved() -> String? {
                // Without a Claude folder there is nothing to guess from.
                let next = AppState(configDir: dir + "/config")
                next.agentEnvironment = AgentEnvironment(home: "/nowhere")
                next.loadSessions()
                return next.sessions.first?.agentSessionId
            }
            let id = state.openWorktreeSession(project: Project(name: "p", repositoryPath: work), worktreePath: work, branch: "main", sandboxBackend: .off)
            #expect(state.sessions.first?.agentSessionId == b)
            #expect(saved() == nil)

            state.fetchClaudeAgents = { [] }
            let terminal = state.terminalSession(for: try #require(state.sessions.first))
            terminal.environment = { ["HOME=\(dir)", "TERM=xterm-256color", "PATH=/usr/bin:/bin"] }
            state.startSession(id)
            for _ in 0..<250 where terminal.terminalView == nil { try await Task.sleep(for: .milliseconds(20)) }
            terminal.terminalView?.bellStyle = .none
            #expect(saved() == b)
        }
    }

    /// Canopy stops asking Claude after three failures. When Claude is found
    /// again, for example after "Try again", it has to ask.
    @Test func asksAgainOnceClaudeIsFound() async throws {
        let (state, tab, _) = claudeTab()
        var asked = 0
        state.fetchClaudeAgents = { asked += 1; return nil }
        func ask(upTo count: Int) async throws {
            for _ in 0..<500 where asked < count {
                state.refreshConversation(for: tab)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await ask(upTo: 3)
        state.refreshConversation(for: tab)
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked == 3)
        state.agentEnvironment = AgentEnvironment(home: "/nowhere", executables: [.claude: "/bin/claude"])
        try await ask(upTo: 4)
        #expect(asked == 4)
    }
}
