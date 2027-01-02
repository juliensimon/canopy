import Testing
import Foundation
@testable import Canopy

/// What a tab runs, or why it runs nothing. A session that cannot run as chosen
/// must not start as something else: another agent, another folder, no sandbox.
@Suite("Agent launch")
@MainActor
struct AgentLaunchTests {
    private let id = "0a1b2c3d-0000-4000-8000-0000000000ff"
    private let fm = FileManager.default

    /// A state whose home is a temporary folder, with every agent installed.
    private func withState(_ body: (AppState, String) async throws -> Void) async throws {
        let dir = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-launch-\(UUID().uuidString)"
        try fm.createDirectory(atPath: dir + "/work", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let state = AppState(configDir: dir + "/config")
        state.settings.otherAgentsSandbox = SandboxChoice(.off)
        state.agentEnvironment = AgentEnvironment(
            home: dir, executables: Dictionary(uniqueKeysWithValues: AgentKind.all.map { ($0, "/usr/bin/true") }))
        defer { state.stopAllSessions() }
        try await body(state, dir)
    }

    private func write(_ path: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "{}\n".write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func wait(_ seconds: TimeInterval = 15, until condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func command(_ plan: LaunchPlan) -> String? {
        if case .run(let command, _) = plan { return command }
        return nil
    }

    private func reason(_ plan: LaunchPlan) -> String {
        if case .refuse(let reason) = plan { return reason }
        return ""
    }

    // MARK: - Commands

    @Test(arguments: [
        ("claude", "claude --session-id ID --x", "claude --resume ID --x"),
        ("codex", "codex --no-daemon --x", "codex resume ID --no-daemon --x"),
        ("vibe", "vibe --x --session-id ID", "vibe --x --resume ID"),
        ("pi", "pi --x --session-id ID", "pi --x --session-id ID"),
        ("opencode", "opencode --standalone --x --session ID", "opencode --standalone --x --session ID"),
    ])
    func commandsPerAgent(name: String, new: String, resume: String) throws {
        let agent = try #require(Agents.adapter(for: AgentKind(rawValue: name)))
        let newId = name == "codex" ? nil : "ID"
        #expect(agent.command(launcher: agent.executable, flags: "--x", conversation: .new(id: newId)) == new)
        #expect(agent.command(launcher: agent.executable, flags: "--x", conversation: .resume(id: "ID")) == resume)
        #expect(!agent.command(launcher: agent.executable, flags: "  ", conversation: .resume(id: "ID")).contains("  "))
    }

    /// Codex refuses a flag given twice. A server someone chose is theirs.
    @Test(arguments: ["--search --no-daemon", "--remote unix:///tmp/s", "--remote=ws://host:1"])
    func codexServerFlagsAreLeftAlone(flags: String) {
        let codex = CodexAdapter()
        #expect(codex.command(launcher: "codex", flags: flags, conversation: .new(id: nil)) == "codex \(flags)")
        #expect(codex.command(launcher: "codex", flags: flags, conversation: .resume(id: "ID")) == "codex resume ID \(flags)")
    }

    @Test func everyAgentHasAnAdapter() {
        #expect(AgentKind.all.compactMap { Agents.adapter(for: $0)?.kind } == AgentKind.all)
        #expect(Agents.adapter(for: AgentKind(rawValue: "future")) == nil)
    }

    @Test func openCodeIdIsAcceptable() throws {
        let agent = try #require(Agents.adapter(for: .opencode))
        let session = UUID()
        let new = try #require(agent.newConversationId(for: session))
        #expect(new.wholeMatch(of: #/ses_[0-9a-z]{26}/#) != nil)
        #expect(agent.isValidId(new))
        #expect(agent.newConversationId(for: session) == new)
        #expect(agent.newConversationId(for: UUID()) != new)
    }

    @Test(arguments: AgentKind.all) func junkIdNeverReachesTheShell(kind: AgentKind) async throws {
        try await withState { state, dir in
            for junk in ["x; rm -rf /", "ses_$(reboot)aaaaaaaaaaaaaaaa", "", "../../etc"] {
                let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agent: kind, agentSessionId: junk)
                let text = try #require(command(state.launchPlan(for: session)))
                #expect(junk.isEmpty || !text.contains(junk))
                #expect(!text.contains("resume"))
            }
        }
    }

    // MARK: - New or resumed

    @Test(arguments: [AgentKind.claude, .codex, .vibe]) func missingConversationStartsANewOne(kind: AgentKind) async throws {
        try await withState { state, dir in
            let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agent: kind, agentSessionId: id)
            #expect(command(state.launchPlan(for: session))?.contains("resume") == false)

            let saved = [
                AgentKind.claude: "/.claude/projects/" + (dir + "/work").replacing(#/[^a-zA-Z0-9]/#, with: "-") + "/\(id).jsonl",
                .codex: "/.codex/sessions/2027/01/01/rollout-2027-01-01T12-56-44-\(id).jsonl",
                .vibe: "/.vibe/logs/session/unified/\(id)/CURRENT",
            ]
            try write(dir + #require(saved[kind]))
            let plan = state.launchPlan(for: session)
            #expect(command(plan)?.contains("resume \(id)") == true)
            guard case .run(_, let assigned) = plan else { return }
            #expect(assigned == nil)
        }
    }

    /// Codex packs conversations it has not used for a while.
    @Test func packedCodexConversationStillResumes() async throws {
        try await withState { state, dir in
            try write(dir + "/.codex/sessions/2026/12/01/rollout-2026-12-01T12-56-44-\(id).jsonl.zst")
            let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agent: .codex, agentSessionId: id)
            #expect(command(state.launchPlan(for: session)) == "codex resume \(id) --no-daemon")
        }
    }

    /// Vibe refuses an id it has already saved.
    @Test func takenIdIsNotReused() async throws {
        try await withState { state, dir in
            let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agent: .vibe)
            guard case .run(_, let first?) = state.launchPlan(for: session) else { Issue.record("no id"); return }
            try write(dir + "/.vibe/logs/session/unified/\(first)/CURRENT")
            guard case .run(let text, let second?) = state.launchPlan(for: session) else { Issue.record("no id"); return }
            #expect(first != second)
            #expect(text.contains("--session-id \(second)"))
        }
    }

    // MARK: - Refusals

    @Test func refusals() async throws {
        try await withState { state, dir in
            let work = dir + "/work"
            @MainActor func refused(_ session: SessionInfo, _ text: String, line: Int = #line) {
                let why = reason(state.launchPlan(for: session))
                #expect(why.contains(text), "line \(line): \(why)")
            }
            refused(SessionInfo(name: "s", workingDirectory: work, agent: AgentKind(rawValue: "future")), "future")
            refused(SessionInfo(name: "s", workingDirectory: dir + "/gone"), "no longer exists")
            refused(SessionInfo(name: "s", workingDirectory: work, projectId: UUID()), "project")
            for backend in [SandboxBackend.claudeNative, .dockerSbx, .appleContainer] {
                refused(SessionInfo(name: "s", workingDirectory: work, agent: .codex, sandboxBackend: backend), "Codex can't run")
            }
            refused(SessionInfo(name: "s", workingDirectory: NSHomeDirectory(), sandboxBackend: .appleContainer), "home folder")
            refused(SessionInfo(name: "s", workingDirectory: work, agentFlags: "--x\nreboot"), "control character")

            state.agentEnvironment?.executables[.pi] = nil
            refused(SessionInfo(name: "s", workingDirectory: work, agent: .pi), "brew install pi-coding-agent")
            // A VM brings its own Claude.
            state.agentEnvironment?.executables[.claude] = nil
            refused(SessionInfo(name: "s", workingDirectory: work), "brew install --cask claude-code")
            #expect(command(state.launchPlan(for: SessionInfo(name: "s", workingDirectory: work, sandboxBackend: .appleContainer))) != nil)
            // The shell never answered. That says nothing about what is installed.
            state.agentEnvironment?.isComplete = false
            #expect(command(state.launchPlan(for: SessionInfo(name: "s", workingDirectory: work))) != nil)
        }
    }

    /// Claude takes the last `--settings`, and Canopy's turns the sandbox on.
    @Test(arguments: ["--settings '{}'", "--settings=x.json", "--verbose --settings x.json", #""--settings" x.json"#, "'--settings=x.json'"])
    func claudesOwnSandboxCannotBeTurnedOffByFlags(flags: String) async throws {
        try await withState { state, dir in
            let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agentFlags: flags, sandboxBackend: .claudeNative)
            #expect(reason(state.launchPlan(for: session)).contains("--settings"))
            var without = session
            without.sandboxChoice = SandboxChoice(.off)
            #expect(command(state.launchPlan(for: without))?.contains(flags) == true)
            // After this one, everything is text for Claude.
            var text = session
            text.agentFlags = "-- fix the tests"
            let start = try #require(command(state.launchPlan(for: text)))
            #expect(try #require(start.range(of: "--settings")).lowerBound < (try #require(start.range(of: "-- fix"))).lowerBound)
        }
    }

    /// A Mac that is busy for a moment. Without an answer Canopy knows neither
    /// where Claude is nor which folders the agents use.
    @Test func aShellThatDidNotAnswerIsAskedAgain() async throws {
        try await withState { state, dir in
            var answers = [false, true, false]
            var asked = 0
            state.askLoginShell = {
                asked += 1
                return AgentEnvironment(home: dir, isComplete: answers.removeFirst())
            }
            state.agentEnvironment = nil
            #expect(await !state.loadAgentEnvironment().isComplete)
            // Not for each tab that is being restored: it can take 5 seconds.
            #expect(await !state.loadAgentEnvironment().isComplete)
            #expect(asked == 1)
            state.environmentPause = 0
            #expect(await state.loadAgentEnvironment().isComplete)
            #expect(await state.loadAgentEnvironment().isComplete)
            #expect(asked == 2)
        }
    }

    /// Session, project, global: whichever decides, an unknown sandbox stops it.
    @Test func unknownSandboxNeverMeansOff() async throws {
        try await withState { state, dir in
            func decode<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }
            let inSession: SessionInfo = try decode(
                #"{"id":"\#(UUID().uuidString)","name":"s","workingDirectory":"\#(dir)/work","createdAt":1,"sandboxBackend":"future"}"#)
            #expect(reason(state.launchPlan(for: inSession)).contains("future"))

            let project: Project = try decode(
                #"{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/tmp/p","sandboxBackend":"future"}"#)
            state.projects = [project]
            var session = SessionInfo(name: "s", workingDirectory: dir + "/work", projectId: project.id)
            #expect(reason(state.launchPlan(for: session)).contains("future"))
            session.sandboxBackend = .off
            #expect(command(state.launchPlan(for: session)) != nil)

            state.settings = try decode(#"{"sandboxBackend":"future"}"#)
            #expect(reason(state.launchPlan(for: SessionInfo(name: "s", workingDirectory: dir + "/work"))).contains("future"))
        }
    }

    // MARK: - Starting

    @Test func missingFolderStartsNoShell() async throws {
        try await withState { state, dir in
            for autoStart in [true, false] {
                state.settings.autoStartClaude = autoStart
                state.createSession(name: "s", directory: dir + "/gone")
                let session = try #require(state.sessions.last)
                state.startSession(session.id)
                let terminal = state.terminalSession(for: session)
                #expect(try await wait { terminal.launchRefusal != nil })
                #expect(terminal.terminalView == nil)
            }
        }
    }

    @Test func startsWithoutBeingShown() async throws {
        try await withState { state, dir in
            // `--version` ends at once if the agent happens to be installed.
            state.settings.agentFlags["codex"] = "--version >/dev/null 2>&1; printf hi > '\(dir)/made'"
            state.settings.defaultAgent = .codex
            state.createSession(name: "s", directory: dir + "/work")
            let session = try #require(state.sessions.last)
            let terminal = state.terminalSession(for: session)
            terminal.environment = { ["HOME=\(dir)", "PATH=/usr/bin:/bin", "TERM=xterm-256color"] }
            state.startSession(session.id)
            state.startSession(session.id)
            #expect(try await wait { self.fm.fileExists(atPath: dir + "/made") })
            #expect(terminal.runningSandbox == .off)
            state.settings.sandboxBackend = .claudeNative
            #expect(state.currentSandbox(for: session) == .off, "the shield shows what is running, not today's setting")
        }
    }

    @Test func aRefusedTabCanTryAgain() async throws {
        try await withState { state, dir in
            state.settings.autoStartClaude = false
            state.createSession(name: "s", directory: dir + "/later")
            let session = try #require(state.sessions.last)
            let terminal = state.terminalSession(for: session)
            terminal.environment = { ["HOME=\(dir)", "PATH=/usr/bin:/bin", "TERM=xterm-256color"] }
            state.startSession(session.id)
            #expect(try await wait { terminal.launchRefusal != nil })
            try self.fm.createDirectory(atPath: dir + "/later", withIntermediateDirectories: true)
            state.retrySession(session.id)
            #expect(try await wait { terminal.terminalView != nil })
            #expect(terminal.launchRefusal == nil)
        }
    }

    // MARK: - Projects

    @Test func closingAProjectClosesItsSessions() async throws {
        try await withState { state, dir in
            let project = Project(name: "p", repositoryPath: dir + "/work")
            state.addProject(project)
            state.openWorktreeSession(project: project, worktreePath: dir + "/work", branch: "b")
            state.createSession(name: "other", directory: dir + "/work")
            state.removeProject(id: project.id)
            #expect(state.sessions.map(\.name) == ["other"])
        }
    }

    @Test func sessionFromAProjectBelongsToIt() async throws {
        try await withState { state, dir in
            var project = Project(name: "p", repositoryPath: dir + "/work", sandboxBackend: .claudeNative)
            project.agent = .claude
            state.settings.defaultAgent = .codex
            state.addProject(project)
            state.createSession(name: "s", directory: dir + "/work", projectId: project.id)
            let session = try #require(state.sessions.last)
            #expect(state.sandboxBackend(for: session) == .claudeNative)
            #expect(session.agent == .claude)
        }
    }

    // MARK: - Folder names

    /// The command is typed into a shell. A repository can be called anything.
    @Test func folderNamesAreNotRun() async throws {
        try await withState { state, dir in
            let names = ("p$(touch ran)`touch ran`'\"", "w$(touch ran)")
            for name in [names.0, names.1] { try self.fm.createDirectory(atPath: dir + "/" + name, withIntermediateDirectories: true) }
            try self.fm.createDirectory(atPath: dir + "/bin", withIntermediateDirectories: true)
            try "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$HOME/arguments\"\n".write(toFile: dir + "/bin/container", atomically: true, encoding: .utf8)
            chmod(dir + "/bin/container", 0o755)

            let project = Project(name: "p", repositoryPath: dir + "/" + names.0)
            state.projects = [project]
            let session = SessionInfo(name: "s", workingDirectory: dir + "/" + names.1, projectId: project.id,
                                      branchName: "b", worktreePath: dir + "/" + names.1, sandboxBackend: .appleContainer)
            let text = try #require(command(state.launchPlan(for: session)))
            #expect(state.prepareContainer(for: session) == nil)
            for shell in ["/bin/zsh", "/bin/bash"] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: shell)
                process.arguments = ["-c", text]
                process.currentDirectoryURL = URL(fileURLWithPath: session.workingDirectory)
                process.environment = ["HOME": dir, "PATH": "\(dir)/bin:/usr/bin:/bin"]
                try process.run()
                process.waitUntilExit()
                let arguments = try String(contentsOfFile: dir + "/arguments", encoding: .utf8).components(separatedBy: "\n")
                #expect(arguments.contains("\(dir)/\(names.0):\(dir)/\(names.0)"))
                #expect(arguments.contains("\(dir)/\(names.1):\(dir)/\(names.1)"))
                #expect(!self.fm.fileExists(atPath: session.workingDirectory + "/ran"))
            }
        }
    }
}
