import Foundation
import Testing
@testable import Canopy

/// A project can let its sandboxed agents push. That opens the SSH agent and
/// GitHub's sign-in to them, and nothing else of the person's.
@Suite("Sandbox push")
@MainActor
struct SandboxPushTests {
    private let fm = FileManager.default
    private let token = "gho_" + String(repeating: "x", count: 30) + String(UUID().uuidString.prefix(6))

    /// The person's `ssh-agent`, with a made-up key in it.
    private final class Agent {
        let socket: String
        private let process = Process(), folder: String

        /// Where `ssh-agent` itself puts it. A socket's path may have only 104
        /// characters. `/tmp` is a link, as `/var` is, where macOS has its own.
        init(key: String, in parent: String = "/tmp/ssh-") throws {
            folder = parent + UUID().uuidString.prefix(8)
            socket = folder + "/a b"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
            process.arguments = ["-D", "-a", socket]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            for _ in 0..<200 where !FileManager.default.fileExists(atPath: socket) { usleep(10_000) }
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
            add.arguments = ["-q", key]
            add.environment = ["SSH_AUTH_SOCK": socket]
            add.standardError = FileHandle.nullDevice
            try add.run()
            add.waitUntilExit()
            try #require(add.terminationStatus == 0)
        }

        deinit {
            process.terminate()
            try? FileManager.default.removeItem(atPath: folder)
        }
    }

    /// A made-up home with an SSH key and a stand-in for `gh`, which is the
    /// first in the person's `PATH`.
    private func withState(allowsPush: Bool, gh: Bool = true, _ body: (AppState, SandboxGround, SessionInfo) async throws -> Void) async throws {
        let ground = try SandboxGround()
        let made = try await ground.run("git init -q && mkdir ../.ssh && ssh-keygen -q -t ed25519 -N '' -C made-up -f ../.ssh/id_test")
        try #require(made.worked, "\(made.output)")
        try ground.write("Host example\n", to: ".ssh/config")
        try ground.write("example ssh-ed25519 AAAA\n", to: ".ssh/known_hosts")
        try ground.write("private", to: ".ssh/notes")
        try ground.write("""
            #!/bin/sh
            case "$1 $2 $3" in
            "auth token --hostname") [ -z "$GH_CONFIG_DIR" ] && \(gh ? "echo \(token)" : "exit 1") ;;
            "auth git-credential get")
              grep -q 'version: "1"' "$GH_CONFIG_DIR/config.yml" || exit 1
              printf 'username=x-access-token\\npassword=%s\\n' "$(sed -n 's/^    oauth_token: //p' "$GH_CONFIG_DIR/hosts.yml")" ;;
            esac
            """, to: "bin/gh")
        chmod(ground.home + "/bin/gh", 0o755)
        // Noise, and a program that holds the output open.
        for file in [".zshrc", ".bash_profile"] {
            try ground.write("echo hello\nexport PATH=\(ground.home)/bin:$PATH\nexport SSH_AUTH_SOCK=\"$(cat ~/socket 2>/dev/null)\"\nsleep 20 &\n", to: file)
        }
        let state = AppState(configDir: ground.home + "/.config/canopy")
        state.agentEnvironment = AgentEnvironment(
            home: ground.home, executables: Dictionary(uniqueKeysWithValues: AgentKind.all.map { ($0, "/usr/bin/true") }))
        var project = Project(name: "p", repositoryPath: ground.home + "/p")
        project.sandboxAllowsPush = allowsPush
        state.projects = [project]
        defer { state.stopAllSessions() }
        var session = SessionInfo(name: "t", workingDirectory: ground.work, projectId: project.id)
        session.agent = .codex
        try await body(state, ground, session)
        state.removeSandbox(of: session.id)
    }

    private func command(_ plan: LaunchPlan) -> String? {
        if case .run(let command, _) = plan { return command }
        return nil
    }

    /// What the tab's shell runs, with a script in the place of the agent.
    private func run(_ script: String, _ state: AppState, _ ground: SandboxGround, _ session: SessionInfo, socket: String? = nil) async throws -> String {
        try ground.write("#!/bin/sh\n" + script, to: "bin/codex")
        chmod(ground.home + "/bin/codex", 0o755)
        try ground.write(socket ?? "", to: "socket")
        #expect(await state.prepareSandbox(for: session) == nil)
        var variables = ["PATH": ground.home + "/bin:/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
        variables["SSH_AUTH_SOCK"] = socket
        let start = try #require(command(state.launchPlan(for: session)))
        return try await ground.run(start, variables: variables).output
    }

    // MARK: -

    @Test func offByDefault() async throws {
        #expect(!Project(name: "p", repositoryPath: "/p").sandboxAllowsPush)
        let old = #"{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/p"}"#
        var project = try JSONDecoder().decode(Project.self, from: Data(old.utf8))
        #expect(!project.sandboxAllowsPush)
        project.sandboxAllowsPush = true
        #expect(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project)).sandboxAllowsPush)

        try await withState(allowsPush: false) { state, ground, session in
            let agent = try Agent(key: ground.home + "/.ssh/id_test")
            let output = try await run("""
                ssh-add -l; SSH_AUTH_SOCK='\(agent.socket)' ssh-add -l; cat ~/.ssh/config ~/.ssh/id_test.pub; echo "gh:$GH_CONFIG_DIR"
                printf 'protocol=https\\nhost=github.com\\n\\n' | GIT_TERMINAL_PROMPT=0 git credential fill 2>&1 | sed 's/^/git:/'; echo ran
                """, state, ground, session, socket: agent.socket)
            #expect(output.contains("ran"))
            #expect(output.split(whereSeparator: \.isNewline).contains("gh:"), "\(output)")
            // It got as far as asking.
            #expect(output.contains("git:fatal: could not read Username"), "\(output)")
            for secret in ["made-up", "Host example", token] { #expect(!output.contains(secret)) }
        }
    }

    @Test func agentSocketIsReachableOnlyWhenOn() async throws {
        try await withState(allowsPush: true) { state, ground, session in
            let agent = try Agent(key: ground.home + "/.ssh/id_test"), other = try Agent(key: ground.home + "/.ssh/id_test")
            let list = "ssh-add -l | sed 's/^/mine:/'; SSH_AUTH_SOCK='\(other.socket)' ssh-add -l 2>&1 | sed 's/^/other:/'; echo ran"
            let output = try await run(list, state, ground, session, socket: agent.socket)
            #expect(output.contains("mine:256 ") && output.contains("made-up (ED25519)"), "\(output)")
            #expect(!output.contains("other:256 "), "\(output)")
            // Help says so.
            let signed = try await run("""
                git -c user.name=a -c user.email=a@b.c -c gpg.format=ssh -c user.signingkey="$HOME/.ssh/id_test.pub" \
                  commit -q -S --allow-empty -m x && git cat-file commit HEAD | grep -q 'SSH SIGNATURE' && echo signed
                """, state, ground, session, socket: agent.socket)
            #expect(signed.contains("signed"), "\(signed)")
            // Nobody has to have one.
            for missing in [nil, "", "/not/there"] {
                #expect(try await run("echo ran", state, ground, session, socket: missing).contains("ran"))
            }
        }
    }

    /// Agents that may not push can write in the shared temporary folder. One
    /// could put a link there to another program's socket.
    @Test func aSocketThatAgentsCouldReplaceStaysClosed() async throws {
        try await withState(allowsPush: true) { state, ground, session in
            let key = ground.home + "/.ssh/id_test", list = "ssh-add -l 2>&1; echo ran"
            let target = try Agent(key: key), shared = try Agent(key: key, in: "/tmp/cnpy-"), hidden = try Agent(key: key, in: ground.home + "/.ssh/")
            let link = "/tmp/cnpy-\(UUID().uuidString.prefix(8))", outside = ground.home + "/agent", through = ground.home + "/through"
            let cache = ground.home + "/.npm/agent"
            try fm.createDirectory(atPath: ground.home + "/.npm", withIntermediateDirectories: true)
            for path in [link, outside, cache] { try fm.createSymbolicLink(atPath: path, withDestinationPath: target.socket) }
            try fm.createSymbolicLink(atPath: through, withDestinationPath: link)
            defer { try? fm.removeItem(atPath: link) }
            for socket in [shared.socket, link, through, cache] {
                let output = try await run(list, state, ground, session, socket: socket)
                #expect(output.contains("ran") && !output.contains("made-up"), "\(output)")
            }
            // 1Password's is a link, and newer versions of ssh-agent have theirs in `.ssh`.
            for socket in [outside, hidden.socket] {
                let output = try await run(list, state, ground, session, socket: socket)
                #expect(output.contains("made-up"), "\(output)")
            }
            let swap = try await run("mv '\(target.socket)' '\(target.socket)2' && echo swapped; echo ran", state, ground, session)
            #expect(swap.contains("ran") && !swap.contains("swapped"), "\(swap)")
        }
    }

    @Test func privateKeysStayHidden() async throws {
        try await withState(allowsPush: true) { state, ground, session in
            let output = try await run("""
                S="$HOME/.ssh"; cat $S/config $S/known_hosts $S/id_test.pub; cat $S/id_test && echo got-key; cat $S/notes && echo got-notes
                for f in config known_hosts id_test.pub new; do echo a >> $S/$f && echo "changed-$f"; done; echo ran
                """, state, ground, session)
            for text in ["Host example", "example ssh-ed25519", "made-up", "ran"] { #expect(output.contains(text), "\(text)") }
            for text in ["got-", "changed-", "PRIVATE"] { #expect(!output.contains(text), "\(text)") }
        }
    }

    /// Nor is it in a variable: every program of this person can read those of
    /// another, also an agent that may not push.
    @Test func theTokenIsNotTyped() async throws {
        try await withState(allowsPush: true) { state, ground, session in
            let fill = "printf 'protocol=https\\nhost=github.com\\n\\n' | GIT_TERMINAL_PROMPT=0 git credential fill"
            let output = try await run("""
                env | sed 's/^/env:/'; \(fill); \(fill) | sed 's/^/again:/'
                echo a > "$GH_CONFIG_DIR/hosts.yml" && echo changed; cat "$GH_CONFIG_DIR/../profile.sb" && echo read; echo ran
                """, state, ground, session)
            let lines = output.split(whereSeparator: \.isNewline)
            #expect(lines.contains("password=\(token)"), "\(output)")
            #expect(lines.contains("again:password=\(token)"))
            #expect(!lines.contains { $0.hasPrefix("env:") && $0.contains(token) })
            #expect(!lines.contains("changed") && !lines.contains("read"))
            #expect(command(state.launchPlan(for: session))?.contains(token) == false)
            // Several at once, as agents do.
            let many = try await run("for i in 1 2 3 4 5 6 7 8; do \(fill) & done; wait", state, ground, session)
            #expect(many.components(separatedBy: "password=\(token)").count == 9, "\(many)")

            // Another tab, in no project.
            var stranger = SessionInfo(name: "t", workingDirectory: ground.work)
            stranger.agent = .codex
            let hosts = state.sandboxFiles(of: session.id).gitHub + "/hosts.yml"
            #expect(fm.fileExists(atPath: hosts))
            let theirs = try await run("cat '\(hosts)'; echo ran", state, ground, stranger)
            #expect(theirs.contains("ran") && !theirs.contains(token))
            state.removeSandbox(of: stranger.id)

            let found = try fm.attributesOfItem(atPath: hosts)
            #expect(found[.posixPermissions] as? Int == 0o600)
            let folder = URL(fileURLWithPath: state.sandboxFiles(of: session.id).gitHub)
            #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

            // It goes with the tab, with Canopy, with the switch, and at the
            // next start if Canopy crashed.
            @MainActor func isGoneAfter(_ body: @MainActor () async -> Void) async -> Bool {
                _ = await state.prepareSandbox(for: session)
                guard fm.fileExists(atPath: hosts) else { return false }
                await body()
                return !fm.fileExists(atPath: folder.path)
            }
            #expect(await isGoneAfter { state.removeSandbox(of: session.id) })
            #expect(await isGoneAfter { state.stopAllSessions() })
            #expect(await isGoneAfter { _ = AppState(configDir: state.configDir) })
            #expect(await isGoneAfter {
                state.projects[0].sandboxAllowsPush = false
                _ = await state.prepareSandbox(for: session)
            })
        }
    }

    @Test func withoutGitHubTheAgentStillStarts() async throws {
        try await withState(allowsPush: true, gh: false) { state, ground, session in
            let output = try await run("ls \"$GH_CONFIG_DIR\"; echo ran", state, ground, session)
            #expect(output.contains("ran") && output.contains("config.yml") && !output.contains("hosts.yml"), "\(output)")
        }
    }
}
