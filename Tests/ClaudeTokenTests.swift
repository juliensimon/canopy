import Foundation
import Testing
@testable import Canopy

/// Where a test keeps a secret, so that it never touches the person's Keychain.
final class MemoryStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secret: String?
    private let failure: (any Error)?
    init(_ secret: String? = nil, failure: (any Error)? = nil) { self.secret = secret; self.failure = failure }
    private func answer<T>(_ body: () -> T) throws -> T {
        if let failure { throw failure }
        return lock.withLock(body)
    }
    func read() throws -> String? { try answer { secret } }
    func exists() throws -> Bool { try answer { secret != nil } }
    func save(_ new: String) throws { try answer { secret = new } }
    func delete() throws { try answer { secret = nil } }
}

/// The sandbox closes the Keychain, where Claude keeps its sign-in. So a
/// sandboxed Claude gets a token of its own, and nothing else gets that.
@Suite("Claude token")
@MainActor
struct ClaudeTokenTests {
    private let token = "sk-ant-oat01-" + UUID().uuidString

    /// Stand-ins that write down what they were given.
    private func withTabs(
        _ kinds: [(AgentKind, SandboxBackend)], store: MemoryStore, profile: String = "",
        _ body: (AppState, SandboxGround, [TerminalSession]) async throws -> Void
    ) async throws {
        let ground = try SandboxGround()
        for name in ["claude", "vibe"] {
            try ground.write("""
                #!/bin/sh
                # Canopy also asks Claude which conversations are open, from
                # wherever the tests run and with the real variables.
                [ "$HOME" = "\(ground.home)" ] || exit 1
                if [ "$1 $2" = "auth status" ]; then [ -n "$ANTHROPIC_API_KEY" ]; exit $?; fi
                f=$CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR
                { env; if [ -n "$f" ]; then echo "token:$(cat <&"$f")"; fi; echo end; } > "got-$(basename "$0")"
                echo "ran $(basename "$0")"
                """, to: "bin/\(name)")
            chmod(ground.home + "/bin/\(name)", 0o755)
        }
        for file in [".zshrc", ".bash_profile"] { try ground.write(profile, to: file) }
        let state = AppState(configDir: ground.home + "/.config/canopy")
        let environment = AgentEnvironment(
            home: ground.home, executables: [.claude: ground.home + "/bin/claude", .vibe: ground.home + "/bin/vibe"])
        state.agentEnvironment = environment
        state.askLoginShell = { environment }
        state.proveSandbox = { nil }
        state.claudeToken = store
        defer { state.stopAllSessions() }
        state.sessions = try kinds.enumerated().map { index, choice in
            let folder = ground.home + "/w\(index)"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var session = SessionInfo(name: "t", workingDirectory: folder)
            session.agent = choice.0
            session.agentFlags = ""
            session.sandboxChoice = .init(choice.1)
            return session
        }
        let terminals = state.sessions.map { session in
            let terminal = state.terminalSession(for: session)
            terminal.environment = {
                ["HOME=\(ground.home)", "SHELL=/bin/zsh", "TERM=xterm-256color", "PATH=\(ground.home)/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
            }
            return terminal
        }
        for session in state.sessions { state.startSession(session.id) }
        try await body(state, ground, terminals)
        for session in state.sessions { state.removeSandbox(of: session.id) }
    }

    private func wait(_ seconds: TimeInterval = 20, until condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Not the pipe itself: reading that would take it.
    private func filesWithToken(in folder: String) -> [String] {
        let files = FileManager.default
        return (files.enumerator(atPath: folder)?.allObjects as? [String] ?? []).filter { name in
            let path = folder + "/" + name
            guard (try? files.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular else { return false }
            return files.contents(atPath: path)?.range(of: Data(token.utf8)) != nil
        }
    }

    private func isDone(_ path: String, _ ground: SandboxGround) -> Bool { ground.read(path)?.hasSuffix("end\n") == true }

    @Test func asksForATokenInsteadOfStarting() async throws {
        let store = MemoryStore()
        try await withTabs([(.claude, .canopy), (.claude, .canopy)], store: store) { state, ground, terminals in
            let asked = try await wait { terminals.allSatisfy { $0.launchRefusal != nil } }
            #expect(asked)
            #expect(terminals.allSatisfy { $0.claudeTokenNeeded && !$0.isRunning })

            // Copied from a terminal, it can come in several lines. Every tab
            // that waited for it starts.
            let middle = token.index(token.startIndex, offsetBy: 20)
            #expect(await state.saveClaudeToken(" \(token[..<middle])\n  \(token[middle...])\n") == nil)
            let saved = try store.read()
            #expect(saved == token)
            let started = try await wait { isDone("w0/got-claude", ground) && isDone("w1/got-claude", ground) }
            #expect(started)
            #expect(terminals.allSatisfy { !$0.claudeTokenNeeded && $0.launchRefusal == nil })
        }
    }

    @Test(arguments: ["", "  \n", "sk-ant-api03-abc", "export CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-abc", "sk-ant-oat01-a'b"])
    func whatIsNotATokenIsNotSaved(text: String) async throws {
        let store = MemoryStore()
        try await withTabs([], store: store) { state, _, _ in
            #expect(await state.saveClaudeToken(text) != nil)
            let saved = try store.read()
            #expect(saved == nil)
        }
    }

    /// Or a helper in the settings, or Amazon's or Google's cloud: Claude knows.
    @Test func aKeyInTheEnvironmentIsEnough() async throws {
        try await withTabs([(.claude, .canopy)], store: MemoryStore(), profile: "export ANTHROPIC_API_KEY=x") { _, ground, terminals in
            let started = try await wait { isDone("w0/got-claude", ground) }
            #expect(started)
            #expect(terminals[0].launchRefusal == nil)
            #expect(ground.read("w0/got-claude")?.contains("OAUTH_TOKEN") == false)
        }
    }

    @Test func tokenReachesOnlySandboxedClaude() async throws {
        try await withTabs([(.claude, .canopy), (.vibe, .canopy), (.claude, .off)], store: MemoryStore(token)) { state, ground, terminals in
            let started = try await wait {
                isDone("w0/got-claude", ground) && isDone("w1/got-vibe", ground) && isDone("w2/got-claude", ground)
            }
            #expect(started)
            #expect(ground.read("w0/got-claude")?.contains("\ntoken:\(token)\n") == true)
            for other in ["w1/got-vibe", "w2/got-claude"] { #expect(ground.read(other)?.contains("OAUTH_TOKEN") == false, "\(other)") }

            // The same command again, from the shell's history.
            try FileManager.default.removeItem(atPath: ground.home + "/w0/got-claude")
            guard case .run(let command, _) = state.launchPlan(for: state.sessions[0], withToken: true) else { throw CancellationError() }
            terminals[0].sendCommand(command)
            let again = try await wait { isDone("w0/got-claude", ground) }
            #expect(again)
            #expect(ground.read("w0/got-claude")?.contains("\ntoken:\(token)\n") == true)
        }
    }

    /// Every program of the same person can read every other's variables, and no
    /// sandbox rule changes that. So it is not in one.
    @Test func tokenIsInNoFileCommandOrVariable() async throws {
        try await withTabs([(.claude, .canopy)], store: MemoryStore(token)) { state, ground, terminals in
            let started = try await wait { isDone("w0/got-claude", ground) }
            #expect(started)
            let variables = try #require(ground.read("w0/got-claude")?.components(separatedBy: "\ntoken:").first)
            #expect(variables.contains("CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR=") && !variables.contains(token))
            try FileManager.default.removeItem(atPath: ground.home + "/w0/got-claude")
            @MainActor func screen() -> String { String(decoding: terminals[0].terminalView?.getTerminal().getBufferAsData() ?? Data(), as: UTF8.self) }
            let isShown = try await wait { screen().contains("ran claude") }
            #expect(isShown)
            #expect(!screen().contains(token))
            #expect(filesWithToken(in: ground.home) == [])
            #expect(filesWithToken(in: state.sandboxFiles(of: state.sessions[0].id).temporary) == [])
        }
    }

    @Test func aKeychainErrorIsShown() async throws {
        let store = MemoryStore(failure: KeychainError(status: -25293))
        try await withTabs([(.claude, .canopy)], store: store) { state, _, terminals in
            let refused = try await wait { terminals[0].launchRefusal != nil }
            #expect(refused)
            #expect(terminals[0].launchRefusal?.contains("Keychain") == true)
            #expect(!terminals[0].isRunning)
            #expect(await state.saveClaudeToken(token)?.contains("Keychain") == true)
        }
    }

    // MARK: - The pipe

    private func withPipe(_ body: (SecretPipe, String) async throws -> Void) async throws {
        let ground = try SandboxGround(), path = ground.temporary + "/token"
        let pipe = try SecretPipe(path: path, secret: token)
        defer { pipe.close() }
        try await body(pipe, path)
    }

    private func read(_ path: String) async -> String? {
        await Task.detached { FileHandle(forReadingAtPath: path).map { String(decoding: $0.readDataToEndOfFile(), as: UTF8.self) } }.value
    }

    @Test func eachReaderGetsItOnce() async throws {
        try await withPipe { _, path in
            for _ in 0..<50 { #expect(await read(path) == token) }
            let found = try FileManager.default.attributesOfItem(atPath: path)
            #expect(found[.posixPermissions] as? Int == 0o600)
        }
    }

    /// Writing to a pipe that nobody reads ends a program that is not prepared.
    @Test func aReaderThatLeavesAtOnceIsHarmless() async throws {
        try await withPipe { _, path in
            for _ in 0..<50 { close(open(path, O_RDONLY | O_NONBLOCK)) }
            // Two readers at the same moment are not what it is for.
            try await Task.sleep(for: .milliseconds(200))
            #expect(await read(path) == token)
        }
    }

    @Test func nothingIsServedAfterClosing() async throws {
        try await withPipe { pipe, path in
            pipe.close()
            pipe.close()
            #expect(!FileManager.default.fileExists(atPath: path))
            let ended = try await wait(5) { pipe.hasEnded }
            #expect(ended)
        }
    }

    /// Opt-in, because it makes an item in this Mac's real Keychain and removes
    /// it: `CANOPY_KEYCHAIN=1`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_KEYCHAIN"] != nil))
    func theKeychainKeepsIt() throws {
        let item = KeychainItem(service: "Canopy test \(UUID().uuidString)", account: "test")
        defer { try? item.delete() }
        #expect(try item.read() == nil)
        #expect(try !item.exists())
        try item.save("one")
        try item.save("two")
        #expect(try item.read() == "two")
        #expect(try item.exists())
        try item.delete()
        try item.delete()
        #expect(try item.read() == nil)
    }
}
