import Testing
import Foundation
@testable import Canopy

/// A session runs one of five agents, and remembers which. Everything saved
/// before that existed is a Claude session and must launch exactly as it did.
@Suite("Agent model")
@MainActor
struct AgentModelTests {
    private func withState(_ body: (AppState, String) async throws -> Void) async throws {
        let dir = NSTemporaryDirectory() + "canopy-agent-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try await body(AppState(configDir: dir + "/config"), dir)
    }

    private func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    /// The literal shape 1.2.1 writes.
    @Test func oldSessionIsAClaudeSessionWithTheSameCommand() async throws {
        try await withState { state, dir in
            let id = "0A1B2C3D-0000-4000-8000-00000000000A"
            let session: SessionInfo = try decode(#"""
            {"id":"\#(id)","name":"t","workingDirectory":"\#(dir)","createdAt":1,
             "claudeSessionId":"0a1b2c3d-0000-4000-8000-0000000000ff","claudeFlags":"--model opus"}
            """#)
            #expect(session.agent == .claude)
            #expect(session.agentSessionId == "0a1b2c3d-0000-4000-8000-0000000000ff")
            #expect(session.agentFlags == "--model opus")
            // No transcript by that id, so the command starts a new one.
            let launch = state.claudeLaunchCommand(for: session)
            #expect(launch.command == "claude --model opus --session-id \(id)")
            #expect(try roundTrip(session).agentSessionId == session.agentSessionId)
        }
    }

    @Test func unknownAgentSurvivesLoadAndSave() throws {
        let session: SessionInfo = try decode(
            #"{"id":"\#(UUID().uuidString)","name":"t","workingDirectory":"/tmp","createdAt":1,"agent":"future"}"#)
        #expect(!session.agent.isKnown)
        #expect(try roundTrip(session).agent.rawValue == "future")
        #expect(AgentKind.all.filter(\.isKnown).count == 5)
    }

    /// Nil inherits. An empty text is a choice: no flags.
    @Test func flagsAreResolvedPerAgent() async throws {
        try await withState { state, _ in
            state.settings.agentFlags["codex"] = "--a"
            var project = Project(name: "p", repositoryPath: "/tmp/p")
            project.agentFlags["codex"] = ""
            state.projects = [project]

            let plain = SessionInfo(name: "s", workingDirectory: "/tmp", agent: .codex)
            #expect(state.agentFlags(for: plain) == "--a")
            var inProject = SessionInfo(name: "s", workingDirectory: "/tmp", projectId: project.id, agent: .codex)
            #expect(state.agentFlags(for: inProject) == "")
            inProject.agentFlags = "--b"
            #expect(state.agentFlags(for: inProject) == "--b")

            let claude = SessionInfo(name: "s", workingDirectory: "/tmp", projectId: project.id)
            #expect(state.agentFlags(for: claude) == "--permission-mode auto")
            let pi = SessionInfo(name: "s", workingDirectory: "/tmp", agent: .pi)
            #expect(state.agentFlags(for: pi) == "")
        }
    }

    @Test func oldProjectFlagsBecomeClaudeFlags() throws {
        let id = UUID().uuidString
        let none: Project = try decode(#"{"id":"\#(id)","name":"p","repositoryPath":"/tmp/p","claudeFlags":""}"#)
        #expect(none.claudeFlags == "")
        #expect(none.agentFlags == ["claude": ""])
        #expect(try roundTrip(none).claudeFlags == "")
        let inherit: Project = try decode(#"{"id":"\#(id)","name":"p","repositoryPath":"/tmp/p"}"#)
        #expect(inherit.claudeFlags == nil)
        #expect(inherit.agent == nil)

        let settings: CanopySettings = try decode(#"{"claudeFlags":"--model opus"}"#)
        #expect(settings.claudeFlags == "--model opus")
        #expect(settings.defaultAgent == .claude)
        #expect(try roundTrip(settings).claudeFlags == "--model opus")
    }

    @Test func newSessionsUseTheDefaultAgent() async throws {
        try await withState { state, dir in
            state.settings.defaultAgent = .codex
            state.createSession(name: "plain", directory: dir)
            #expect(state.sessions.last?.agent == .codex)

            var project = Project(name: "p", repositoryPath: dir)
            state.openWorktreeSession(project: project, worktreePath: dir, branch: "b")
            #expect(state.sessions.last?.agent == .codex)
            project.agent = .pi
            state.openWorktreeSession(project: project, worktreePath: dir, branch: "b")
            #expect(state.sessions.last?.agent == .pi)
            state.openWorktreeSession(project: project, worktreePath: dir, branch: "b", agent: .vibe)
            #expect(state.sessions.last?.agent == .vibe)
        }
    }

    @Test func worktreeSessionRemembersItsBaseBranch() async throws {
        try await withState { state, dir in
            let repo = dir + "/repo"
            for arguments in [["init", "-q", "-b", "develop", repo],
                              ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com",
                               "commit", "-q", "--allow-empty", "-m", "first"]] {
                let git = Process()
                git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                git.arguments = arguments
                try git.run()
                git.waitUntilExit()
                try #require(git.terminationStatus == 0)
            }
            var project = Project(name: "p", repositoryPath: repo)
            project.worktreeBaseDir = dir + "/worktrees"
            try await state.createWorktreeSession(project: project, branchName: "feature", baseBranch: "develop", agent: .codex)

            let next = AppState(configDir: dir + "/config")
            next.loadSessions()
            #expect(next.sessions.first?.baseBranch == "develop")
            #expect(next.sessions.first?.agent == .codex)
        }
    }
}
