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

    /// A tab whose branch is a command, with only the shell in it. `agent` is a
    /// script that says it is Codex and then does what it is told here.
    private func promptTab(agent script: String, _ body: (AppState, SessionInfo, TerminalSession, String) async throws -> Void) async throws {
        let folder = NSTemporaryDirectory() + "canopy-prompt-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "printf '\\033]7501;state=idle:app=codex\\033\\\\'\n\(script)\n".write(toFile: folder + "/agent", atomically: true, encoding: .utf8)
        let state = isolatedAppState()
        let session = SessionInfo(name: "s", workingDirectory: folder, branchName: "x;>RUN;", agent: .codex)
        state.sessions = [session]
        let terminal = state.terminalSession(for: session)
        terminal.environment = { ["HOME=\(folder)", "TERM=xterm-256color", "PATH=/usr/bin:/bin"] }
        terminal.start(frame: CGRect(x: 0, y: 0, width: 600, height: 300)).bellStyle = .none
        defer { state.stopAllSessions() }
        try await wait { terminal.foreground() == .shell }
        try await Task.sleep(for: .milliseconds(300))
        try await body(state, session, terminal, folder)
    }

    private func wait(until isTrue: () -> Bool) async throws {
        for _ in 0..<250 where !isTrue() { try await Task.sleep(for: .milliseconds(20)) }
    }

    private let prompt = SavedPrompt(title: "t", body: "Review the branch {{branch}}")

    /// A saved prompt is for an agent. A shell must not run it as commands,
    /// whether it is the tab's own or one started in it.
    @Test(arguments: [nil, "sh", "sh -c 'sh; true'"]) func aPromptIsNotRunByAShell(other: String?) async throws {
        try await promptTab(agent: "") { state, session, terminal, folder in
            if let other {
                terminal.sendCommand(other)
                try await wait { terminal.foreground() != .shell }
                try await Task.sleep(for: .milliseconds(300))
            }
            state.sendPrompt(prompt, to: session)
            try await Task.sleep(for: .seconds(1))
            #expect(!FileManager.default.fileExists(atPath: folder + "/RUN"))
            #expect(state.stateProblem?.contains("prompt was not sent") == true)

            // Said next to what was already there, and only once.
            state.stateProblem = "Canopy could not save your tabs."
            state.sendPrompt(prompt, to: session)
            state.sendPrompt(prompt, to: session)
            #expect(state.stateProblem?.components(separatedBy: "\n").count == 2)
            #expect(state.stateProblem?.hasPrefix("Canopy could not save your tabs.") == true)
        }
    }

    @Test func aPromptGoesToTheAgentInFront() async throws {
        try await promptTab(agent: "exec cat > got") { state, session, terminal, folder in
            terminal.sendCommand("sh agent")
            try await wait { terminal.agentInFront == "codex" }
            state.sendPrompt(prompt, to: session)
            func got() -> String { (try? String(contentsOfFile: folder + "/got", encoding: .utf8)) ?? "" }
            try await wait { !got().isEmpty }
            #expect(got() == "Review the branch x;>RUN;\n")
            #expect(state.stateProblem == nil)
        }
    }

    /// Return follows the text by 300 ms. An agent that quits in between leaves
    /// the rest of the text to the shell, which must not get the Return.
    @Test func theReturnOfAPromptDoesNotGoToTheShell() async throws {
        try await promptTab(agent: "stty -icanon; dd bs=1 count=1 > /dev/null 2>&1") { state, session, terminal, folder in
            terminal.sendCommand("sh agent")
            try await wait { terminal.agentInFront == "codex" }
            try await Task.sleep(for: .milliseconds(200))
            state.sendPrompt(prompt, to: session)
            try await wait { terminal.foreground() == .shell }
            try await Task.sleep(for: .seconds(1))
            #expect(terminal.foreground() == .shell)
            #expect(!FileManager.default.fileExists(atPath: folder + "/RUN"))
        }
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
