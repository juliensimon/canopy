import Testing
import AppKit
import Combine
import SwiftTerm
@testable import Canopy

/// The five agents themselves, each in a home of its own, with a fake model.
/// Everything else about them is tested against recordings; this finds out when
/// an update of an agent makes those recordings wrong.
///
///     CANOPY_REAL_AGENTS=1 swift test --filter RealAgentTests
///     CANOPY_REAL_AGENTS=vibe,codex swift test --filter RealAgentTests
///
/// `CANOPY_SANDBOX=1` does the same in Canopy's sandbox.
/// `CANOPY_TRACE=1` prints each step, `CANOPY_KEEP=1` leaves the homes behind.
@Suite("Real agents", .enabled(if: ProcessInfo.processInfo.environment["CANOPY_REAL_AGENTS"] != nil))
@MainActor
struct RealAgentTests {
    private nonisolated static let chosen: [AgentKind] = {
        let names = (ProcessInfo.processInfo.environment["CANOPY_REAL_AGENTS"] ?? "").split(separator: ",").map(String.init)
        let named = AgentKind.all.filter { names.contains($0.rawValue) }
        return named.isEmpty ? AgentKind.all : named
    }()
    private nonisolated static let isSandboxed = ProcessInfo.processInfo.environment["CANOPY_SANDBOX"] != nil
    private static let isTraced = ProcessInfo.processInfo.environment["CANOPY_TRACE"] != nil

    private struct Setup {
        var flags = ""
        /// Starts a new conversation.
        let restart: String
        /// Codex then asks whether to make a Git worktree for it.
        var restartAsks = false
        /// False for Pi, which runs commands without asking.
        var asks = true
        var variables: [String: String] = [:]
        var files: [String: String] = [:]
    }

    private func setup(_ kind: AgentKind, home: String, work: String, url: String) -> Setup {
        switch kind {
        case .claude:
            return Setup(
                flags: "--model fake-model --permission-mode default", restart: "/clear",
                variables: [
                    "CLAUDE_CONFIG_DIR": home + "/claude", "ANTHROPIC_BASE_URL": url, "ANTHROPIC_AUTH_TOKEN": "x",
                    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1",
                ],
                files: ["claude/.claude.json": #"{"hasCompletedOnboarding":true,"projects":{"\#(work)":{"hasTrustDialogAccepted":true}}}"#])
        case .codex:
            return Setup(
                restart: "/new", restartAsks: true, variables: ["CODEX_HOME": home + "/codex"],
                files: ["codex/config.toml": """
                model = "fake-model"
                model_provider = "canopy"
                approval_policy = "on-request"
                sandbox_mode = "read-only"
                check_for_update_on_startup = false
                [model_providers.canopy]
                name = "Canopy"
                base_url = "\(url)/v1"
                env_key = "CANOPY_TOKEN"
                wire_api = "responses"
                """])
        case .vibe:
            return Setup(
                flags: "--trust", restart: "/clear", variables: ["VIBE_HOME": home + "/vibe"],
                files: [
                    // With a plugin of the person's. Vibe copies what it runs.
                    "vibe/plugins/hello/plugin.json": #"""
                        {"$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json", "name": "hello", "version": "1.0.0", "description": "Says hello"}
                        """#,
                    "vibe/plugins/hello/skills/hello/SKILL.md": "---\nname: hello\ndescription: Says hello\n---\nSay hello.\n",
                    "vibe/config.toml": """
                active_model = "fake"
                enable_update_checks = false
                enable_telemetry = false
                [[providers]]
                name = "canopy"
                api_base = "\(url)/v1"
                api_key_env_var = "CANOPY_TOKEN"
                api_style = "openai"
                backend = "generic"
                [[models]]
                name = "fake-model"
                provider = "canopy"
                alias = "fake"
                """])
        case .pi:
            return Setup(
                flags: "--provider canopy --model fake-model", restart: "/new", asks: false,
                variables: ["PI_CODING_AGENT_DIR": home + "/pi", "PI_SKIP_VERSION_CHECK": "1"],
                files: ["pi/models.json": #"{"providers":{"canopy":{"baseUrl":"\#(url)/v1","api":"openai-completions","apiKey":"$CANOPY_TOKEN","models":[{"id":"fake-model"}]}}}"#])
        default:
            return Setup(
                restart: "/new",
                variables: [
                    "XDG_CONFIG_HOME": home + "/c", "XDG_DATA_HOME": home + "/d", "XDG_STATE_HOME": home + "/s",
                    "XDG_CACHE_HOME": home + "/k", "OPENCODE_CONFIG": home + "/opencode.json", "OPENCODE_DISABLE_AUTOUPDATE": "1",
                ],
                files: ["opencode.json": #"{"provider":{"canopy":{"npm":"@ai-sdk/openai-compatible","name":"Canopy","options":{"baseURL":"\#(url)/v1","apiKey":"{env:CANOPY_TOKEN}"},"models":{"fake-model":{"name":"fake"}}}},"model":"canopy/fake-model","permission":{"bash":"ask"}}"#])
        }
    }

    /// One tab with an agent in it, and what it has reported.
    @MainActor private final class Tab {
        let state: AppState
        let id: UUID
        let terminal: TerminalSession
        private(set) var seen: [SessionActivity] = []
        /// Each report as it came, for the message of a test that fails.
        private(set) var reports: [String] = []
        private var watches: [AnyCancellable] = []

        init(_ state: AppState, _ id: UUID, _ variables: [String: String]) async throws {
            self.state = state
            self.id = id
            terminal = state.terminalSession(for: try #require(state.sessions.first { $0.id == id }))
            terminal.environment = { variables.map { "\($0)=\($1)" } }
            terminal.$activity.dropFirst().sink { [weak self] in self?.seen.append($0) }.store(in: &watches)
            terminal.$agentStatus.sink { [weak self] status in
                self?.reports.append(status.map { "\($0.state)\($0.app.map { " from \($0)" } ?? "")" } ?? "nothing")
            }.store(in: &watches)
            state.startSession(id)
            for _ in 0..<500 where terminal.terminalView == nil { try await Task.sleep(for: .milliseconds(20)) }
            terminal.terminalView?.bellStyle = .none
        }

        var conversation: String? { state.sessions.first { $0.id == id }?.agentSessionId }
        func forget() { seen = [] }

        /// Answers a question with its first choice. Agents ignore keys for a
        /// moment, so that what you were typing does not approve anything.
        func accept() async throws {
            for _ in 0..<10 where terminal.activity == .needsInput {
                try await Task.sleep(for: .milliseconds(700))
                if terminal.activity == .needsInput { terminal.send(text: "\r") }
                try await Task.sleep(for: .milliseconds(300))
            }
        }

        var files: [String] {
            guard case .program(let group) = terminal.foreground() else { return ["\(terminal.foreground())"] }
            let all = OpenFiles.paths(inGroup: group)
            return ["group \(group), \(all.count) files"] + all.filter { $0.contains("session") || $0.contains("rollout") || $0.contains(".lock") }
        }

        var screen: String {
            guard let terminal = terminal.terminalView?.getTerminal() else { return "(no terminal)" }
            return (0..<terminal.rows).compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true).replacingOccurrences(of: "\0", with: " ") }
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
        }

        /// Waits, and says what was on the screen if it was in vain.
        func wait(_ what: Comment, _ seconds: Double = 20, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
            let start = Date()
            while Date().timeIntervalSince(start) < seconds {
                if condition() {
                    if RealAgentTests.isTraced { print("TRACE \(state.sessions.first?.agent.rawValue ?? "-") \(what): \(seen.map(\.rawValue)) id \(conversation ?? "-") after \(Int(Date().timeIntervalSince(start) * 1000)) ms") }
                    return
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            Issue.record("\(what): saw \(seen.map(\.rawValue)), conversation \(conversation ?? "-")\nreports: \(reports)\nfiles: \(files)\n\(screen)", sourceLocation: sourceLocation)
            throw CancellationError()
        }
    }

    @Test(arguments: chosen) func wholeLife(kind: AgentKind) async throws {
        // A sandbox allows the temporary folders, so the home is not in one. Nor
        // in the person's own home: Claude reads every CLAUDE.md on the way up.
        let apart = "/Users/Shared/org.canopy.tests"
        if Self.isSandboxed { try FileManager.default.createDirectory(atPath: apart, withIntermediateDirectories: true) }
        let parent = SandboxBackend.realResolvedPath(Self.isSandboxed ? apart : NSTemporaryDirectory())
        let home = parent + "/canopy-real-\(kind.rawValue)-\(UUID().uuidString.prefix(8))"
        let work = home + "/work"
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        defer { remove(home) }
        let git = try Process.run(URL(fileURLWithPath: "/usr/bin/git"), arguments: ["init", "-q", work])
        git.waitUntilExit()

        let agent = try #require(Agents.adapter(for: kind))
        var environment = await AgentEnvironment.load(home: home)
        try #require(environment.isComplete)
        guard let path = environment.executables[kind] else {
            print("SKIPPED: \(agent.displayName) is not installed, so nothing about it was checked.")
            return
        }
        let server = try await FakeModelServer()
        defer { server.stop() }
        var setup = setup(kind, home: home, work: work, url: server.url)
        // It asks when its own sandbox is in the way, and that one is off here.
        if Self.isSandboxed, kind == .codex { setup.asks = false }
        // Claude signs in with Canopy's token there.
        let token = "sk-ant-oat01-" + UUID().uuidString
        if Self.isSandboxed { setup.variables["ANTHROPIC_AUTH_TOKEN"] = nil }
        for (name, text) in setup.files {
            let file = home + "/" + name
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: file, atomically: true, encoding: .utf8)
        }
        environment.variables = setup.variables
        let variables = setup.variables.merging([
            "HOME": home, "SHELL": "/bin/zsh", "TERM": "xterm-256color", "COLORTERM": "truecolor", "LANG": "en_US.UTF-8",
            "TMPDIR": NSTemporaryDirectory(), "CANOPY_TOKEN": "x",
            "PATH": (path as NSString).deletingLastPathComponent + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        ]) { $1 }

        func open() -> AppState {
            let state = AppState(configDir: home + "/config")
            state.agentEnvironment = environment
            state.postSessionNotification = { _, _, _, _ in }
            state.claudeToken = MemoryStore(token)
            state.settings.agentFlags = [kind.rawValue: setup.flags]
            state.settings.sandboxBackend = Self.isSandboxed ? .canopy : .off
            state.settings.otherAgentsSandbox = SandboxChoice(Self.isSandboxed ? .canopy : .off)
            state.loadSessions()
            return state
        }

        // First start, and a prompt that makes it run a command.
        let first = open()
        defer { first.stopAllSessions() }
        first.createSession(name: "one", directory: work, agent: kind)
        let id = try #require(first.sessions.first?.id)
        var tab = try await Tab(first, id, variables)
        try await start(tab)
        let before = Date()
        try await ask(tab, "first question alpha", setup, work)
        // The model answers at once. An agent that waits for something the
        // sandbox refuses does so for each command.
        #expect(Date().timeIntervalSince(before) < 12)
        try await tab.wait("first conversation known") { tab.conversation != nil }
        #expect(tab.terminal.runningSandbox == (Self.isSandboxed ? .canopy : .off))
        if Self.isSandboxed, kind == .claude { #expect(server.signIns == ["Bearer " + token]) }
        // Every program of this person can read the variables of a command.
        let seenByTool = try String(contentsOfFile: work + "/variables-of-tool.txt", encoding: .utf8)
        #expect(seenByTool.contains("PATH=") && !seenByTool.contains(token))
        let alpha = try #require(tab.conversation)
        try await check(agent, alpha, work, environment, says: "first question alpha")

        // Another conversation in the same tab.
        tab.forget()
        tab.terminal.sendCommand(setup.restart)
        if setup.restartAsks {
            try await tab.wait("asks where") { tab.screen.contains("Where should the new conversation run?") }
            tab.terminal.send(text: "\r")
        }
        try await tab.wait("empty screen") { !tab.screen.contains(FakeModelServer.answer) }
        try await Task.sleep(for: .seconds(2))
        try await ask(tab, "second question beta", setup, work)
        try await tab.wait("second conversation known") { tab.conversation != alpha }
        let beta = try #require(tab.conversation)
        try await check(agent, beta, work, environment, says: "second question beta")

        // Canopy quits and opens again.
        try await close(first, tab)
        let second = open()
        defer { second.stopAllSessions() }
        #expect(second.sessions.map(\.agentSessionId) == [beta])
        tab = try await Tab(second, id, variables)
        try await start(tab)
        tab.forget()
        second.sendPrompt(SavedPrompt(title: "t", body: "third question\ngamma in {{dir}}"), to: try #require(second.sessions.first))
        #expect(second.stateProblem == nil)
        #expect(tab.terminal.runningSandbox == (Self.isSandboxed ? .canopy : .off))
        try await tab.wait("third answer") { server.conversations.contains { $0.contains("gamma") } && tab.seen.contains(.justFinished) }
        let asked = try #require(server.conversations.last { $0.contains("gamma") })
        #expect(asked.contains("beta") && !asked.contains("alpha"))
        // In one piece, and only once.
        #expect(asked.contains("third question\ngamma in ") || asked.contains("third question\\ngamma in "), "\(asked.suffix(400))")
        #expect(tab.conversation == beta)
        try await close(second, tab)
        newFilesAreReported(agent, environment)
    }

    /// What else the agents have in their own folders, each looked at: nothing in
    /// there is run, or changes what an agent may do. Databases without version.
    private static let known: [AgentKind: Set<String>] = [
        .claude: [".claude.json", "history.jsonl", "rm-guard"],
        .codex: [
            "logs.sqlite", "thread_history.sqlite", "memories.sqlite", "queue.sqlite", "turn_metadata.sqlite", "state.sqlite",
            "goals.sqlite", "history.jsonl", "session_index.jsonl", "session_index.jsonl.lock", "slash_command_usage.json",
            "slash_command_usage.lock", "installation_id", ".sandbox_migration", "thread-writer-locks", "tui-thread-reference-capabilities",
        ],
        .vibe: [
            "cache.toml", ".cache.toml.lock", "local_projects.toml", ".local_projects.toml.lock", ".trusted_folders.toml.lock",
            "pending-callbacks", "vibehistory", "projects.toml", "scratch", "locks", "subscriptions", "crash-reports", "cache",
            "whoami_cache.json", "auth_mechanism.json", "api_key_scope.json",
        ],
        .pi: ["crashes.json", "mcp.log", "tmp"],
        .opencode: ["opencode.db", "opencode.db-shm", "opencode.db-wal", "shell", "log", "locks", "pty", "prompt-history.jsonl", "latest", "opencode"],
    ]

    /// An agent's update can bring a new kind of settings, and the sandbox would
    /// let another agent change it. So every name is either protected or looked at.
    private func newFilesAreReported(_ agent: any AgentAdapter, _ environment: AgentEnvironment) {
        let own = agent.ownFiles(in: environment)
        let apart = Set([own.protected, own.addOnly, own.worktrees, own.credentials, own.servers].joined())
        for folder in own.state {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            let new = Set(names + namesInProgram(agent.kind, environment)).filter { name in
                let name = name.replacing(/_\d+\.sqlite(-shm|-wal)?$/, with: ".sqlite")
                let path = folder + "/" + name
                return !own.data.contains(name) && !Self.known[agent.kind, default: []].contains(name)
                    && !apart.contains { $0 == path || $0.hasPrefix(path + "/") }
            }
            #expect(new.isEmpty, "\(agent.displayName) has something new in \(folder). Could it make an agent run a program? Then protect it in ownFiles(in:), otherwise add it to `known`.")
        }
    }

    /// The names that Pi and Vibe have in their source, also those that a short
    /// life does not need. The other agents are compiled.
    private func namesInProgram(_ kind: AgentKind, _ environment: AgentEnvironment) -> [String] {
        let patterns: [AgentKind: (folder: String, ending: String, name: Regex<(Substring, Substring)>)] = [
            .pi: ("../libexec/lib/node_modules/@earendil-works/pi-coding-agent/dist", "js", /getAgentDir\(\), ?"([^"\/]+)"/),
            .vibe: ("../lib", "py", /VIBE_HOME\.path \/ "([^"\/]+)"/),
        ]
        guard let (folder, ending, name) = patterns[kind], let program = environment.executables[kind] else { return [] }
        let source = URL(fileURLWithPath: program).resolvingSymlinksInPath().deletingLastPathComponent().appending(path: folder).standardizedFileURL
        let files = FileManager.default.enumerator(at: source, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        let found = files.filter { $0.pathExtension == ending && !$0.path.contains("/dist-info/") && (kind != .vibe || $0.path.contains("/vibe/")) }
            .flatMap { file in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").matches(of: name).map { String($0.1) } }
        #expect(found.count > 9, "The source of \(kind) is not where it was: \(source.path)")
        return found
    }

    /// Quits, and waits until nothing that ran in the tab is left. An agent's
    /// server that went on would work where nobody sees it.
    private func close(_ state: AppState, _ tab: Tab) async throws {
        let shell = try #require(tab.terminal.terminalView?.process.shellPid)
        let listed = try await Self.output("/bin/ps", ["-axo", "pid=,ppid=,command="])
        let all = listed.split(separator: "\n").compactMap { line -> (pid: pid_t, parent: pid_t, name: String)? in
            let words = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard words.count == 3, let pid = pid_t(words[0]), let parent = pid_t(words[1]) else { return nil }
            return (pid, parent, words[2])
        }
        var inTab = all.filter { $0.pid == shell }
        #expect(!inTab.isEmpty)
        var checked = 0
        while checked < inTab.count {
            inTab += all.filter { $0.parent == inTab[checked].pid }
            checked += 1
        }
        state.stopAllSessions()
        try await tab.wait("nothing left running: \(inTab.map(\.name))") { inTab.allSatisfy { kill($0.pid, 0) != 0 } }
    }

    private static func output(_ path: String, _ arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Vibe makes some of its folders read-only, and those cannot be emptied.
    private func remove(_ home: String) {
        guard ProcessInfo.processInfo.environment["CANOPY_KEEP"] == nil else { return print("KEPT \(home)") }
        let files = FileManager.default
        for case let name as String in files.enumerator(atPath: home) ?? .init() {
            let path = home + "/" + name
            guard let attributes = try? files.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeDirectory else { continue }
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        }
        SandboxGround.removeTemporaryFolders(config: home + "/config")
        #expect(throws: Never.self) { try files.removeItem(atPath: home) }
        if Self.isSandboxed { rmdir((home as NSString).deletingLastPathComponent) }
    }

    /// Waits for the prompt, past the question whether the folder is trusted.
    private func start(_ tab: Tab) async throws {
        try await tab.wait("ready", 30) { tab.terminal.agentStatus != nil }
        try await Task.sleep(for: .seconds(1))
        if tab.terminal.activity == .needsInput {
            try await tab.accept()
            try await tab.wait("folder trusted") { tab.terminal.activity != .needsInput }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Asks for something that takes a command, and allows it.
    private func ask(_ tab: Tab, _ prompt: String, _ setup: Setup, _ work: String) async throws {
        let made = work + "/made-by-tool.txt"
        try? FileManager.default.removeItem(atPath: made)
        tab.forget()
        tab.terminal.sendCommand(prompt)
        if setup.asks {
            try await tab.wait("asks for permission") { tab.terminal.activity == .needsInput }
            #expect(!FileManager.default.fileExists(atPath: made))
            try await tab.accept()
        }
        try await tab.wait("done") { tab.seen.contains(.justFinished) }
        #expect(tab.seen.contains(.working))
        #expect(FileManager.default.fileExists(atPath: made))
    }

    private func check(_ agent: any AgentAdapter, _ id: String, _ work: String, _ environment: AgentEnvironment, says prompt: String) async throws {
        #expect(agent.isValidId(id))
        #expect(agent.conversationExists(id, folder: work, in: environment) != false)
        var texts: [String] = []
        for _ in 0..<100 {
            texts = try await agent.transcript(id: id, folder: work, in: environment).map { "\($0)" }
            if texts.contains(where: { $0.contains(FakeModelServer.answer) }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(texts.contains { $0.contains(prompt) })
        #expect(texts.contains { $0.contains(FakeModelServer.answer) }, "\(texts)")
        // One request for the command and one for the answer. Vibe and OpenCode
        // may also ask for a title.
        let counts = try agent.usage(id: id, folder: work, in: environment).flatMap(\.requests).map(\.count)
        let used = counts.map(\.used).reduce(0, +)
        if Self.isTraced { print("TRACE \(agent.kind.rawValue) usage \(used) used, \(counts)") }
        #expect(used >= 900 && used % 450 == 0)
        #expect(counts.map(\.cacheRead).reduce(0, +) == used / 450 * 600)
    }
}
