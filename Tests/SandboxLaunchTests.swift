import Foundation
import Testing
@testable import Canopy

/// How a session gets into Canopy's sandbox, and when it starts nothing.
@Suite("Sandbox launch")
@MainActor
struct SandboxLaunchTests {
    private let fm = FileManager.default

    /// A made-up home with a folder to work in and every agent installed.
    private func withState(_ body: (AppState, SandboxGround) async throws -> Void) async throws {
        let ground = try SandboxGround()
        let state = AppState(configDir: ground.home + "/.config/canopy")
        state.settings.sandboxBackend = .canopy
        state.settings.otherAgentsSandbox = SandboxChoice(.canopy)
        state.agentEnvironment = AgentEnvironment(
            home: ground.home, executables: Dictionary(uniqueKeysWithValues: AgentKind.all.map { ($0, "/usr/bin/true") }))
        defer { state.stopAllSessions() }
        try await body(state, ground)
    }

    private func session(_ kind: AgentKind, in folder: String, flags: String? = nil) -> SessionInfo {
        var session = SessionInfo(name: "t", workingDirectory: folder)
        session.agent = kind
        session.agentFlags = flags
        return session
    }

    private func command(_ plan: LaunchPlan) -> String? {
        if case .run(let command, _) = plan { return command }
        return nil
    }

    private func reason(_ plan: LaunchPlan) -> String {
        if case .refuse(let reason) = plan { return reason }
        return ""
    }

    private func wait(_ seconds: TimeInterval = 15, until condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - Commands

    @Test(arguments: AgentKind.all) func eachAgentsExactCommand(kind: AgentKind) async throws {
        try await withState { state, ground in
            let session = session(kind, in: ground.work, flags: "--x")
            let id = session.id.uuidString, low = id.lowercased(), temporary = "/private/tmp/canopy-" + low.filter { $0 != "-" }.prefix(12)
            let own = switch kind {
            case .claude: #"CLAUDE_CODE_TMPDIR='\#(temporary)' DISABLE_AUTOUPDATER='1' TMPDIR='\#(temporary)' claude --settings '{"sandbox":{"enabled":false}}' --x --session-id \#(id)"#
            case .codex: #"TMPDIR='\#(temporary)' codex --no-daemon -c 'sandbox_mode="danger-full-access"' -c 'projects={"\#(ground.work)"={trust_level="trusted"}}' --x"#
            case .vibe: "TMPDIR='\(temporary)' VIBE_EXPERIMENTAL_SHARED_APP_SERVER='0' vibe --trust --x --session-id \(low)"
            case .pi: "TMPDIR='\(temporary)' pi --approve --x --session-id \(low)"
            default: "OPENCODE_PTY_SOCKET_DIR='\(temporary)' TMPDIR='\(temporary)' XDG_CACHE_HOME='\(ground.home)/Library/Caches/com.canopy.app/sandbox' opencode --standalone --x --session ses_\(low.filter { $0 != "-" }.prefix(26))"
            }
            #expect(command(state.launchPlan(for: session)) == """
                /usr/bin/sandbox-exec -D TTY="$(tty)" -f '\(ground.home)/.config/canopy/v2/sandbox/\(low)/profile.sb' \
                /usr/bin/env -u SSH_AUTH_SOCK -u GH_TOKEN -u GITHUB_TOKEN \
                -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \(own)
                """)
        }
    }

    /// The command as the shell runs it, with an agent that tells what it got.
    @Test(arguments: [#"it's "a\b" (c)"#, "plain"])
    func whatTheAgentGets(name: String) async throws {
        try await withState { state, ground in
            let folder = ground.work + "/" + name
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try ground.write("#!/bin/sh\nfor a in \"$@\"; do printf 'arg:%s\\n' \"$a\"; done; env; echo a > inside; echo a > ../outside\n", to: "bin/codex")
            chmod(ground.home + "/bin/codex", 0o755)
            let session = session(.codex, in: folder, flags: "")
            #expect(await state.prepareSandbox(for: session) == nil)
            let start = try #require(command(state.launchPlan(for: session)))
            let result = try await ground.run("cd \"$F\" && " + start, variables: [
                "F": folder, "PATH": ground.home + "/bin:/usr/bin:/bin", "GH_TOKEN": "planted-1", "SSH_AUTH_SOCK": "/planted-2",
                "AWS_SECRET_ACCESS_KEY": "planted-3", "OPENAI_API_KEY": "its-own",
            ])
            let toml = folder.replacingOccurrences(of: #"\"#, with: #"\\"#).replacingOccurrences(of: #"""#, with: #"\""#)
            #expect(result.output.contains("arg:projects={\"\(toml)\"={trust_level=\"trusted\"}}"))
            #expect(!result.output.contains("planted"))
            // Agents get their own keys this way.
            #expect(result.output.contains("OPENAI_API_KEY=its-own"))
            #expect(result.output.contains("TMPDIR=/private/tmp/canopy-"))
            #expect(fm.fileExists(atPath: folder + "/inside"))
            #expect(!fm.fileExists(atPath: ground.work + "/outside"))
            state.removeSandbox(of: session.id)
        }
    }

    @Test func offIsUnchanged() async throws {
        try await withState { state, ground in
            state.settings.sandboxBackend = .off
            state.settings.otherAgentsSandbox = SandboxChoice(.off)
            #expect(command(state.launchPlan(for: session(.vibe, in: ground.work, flags: "")))?.hasPrefix("vibe --session-id") == true)
            #expect(command(state.launchPlan(for: session(.claude, in: ground.work, flags: "")))?.hasPrefix("claude --session-id") == true)
        }
    }

    // MARK: - Refusing

    /// Everything in it could be changed.
    @Test func homeFolderIsRefused() async throws {
        try await withState { state, ground in
            for folder in [ground.home, ground.root, "/"] {
                #expect(reason(state.launchPlan(for: session(.pi, in: folder))).contains("home folder"), "\(folder)")
            }
        }
    }

    @Test(arguments: [
        (AgentKind.codex, "--sandbox workspace-write"), (.codex, "-s read-only"), (.codex, "--sandbox=read-only"),
        (.codex, "--full-auto"), (.codex, #"-c sandbox_mode="read-only""#),
        (.claude, "--settings '{}'"), (.claude, "--settings=x.json"),
    ])
    func ownSandboxFlagsAreRefused(kind: AgentKind, flags: String) async throws {
        try await withState { state, ground in
            let reason = reason(state.launchPlan(for: session(kind, in: ground.work, flags: "--a " + flags)))
            #expect(reason.contains("flags"), "\(reason)")
            state.settings.sandboxBackend = .off
            state.settings.otherAgentsSandbox = SandboxChoice(.off)
            #expect(command(state.launchPlan(for: session(kind, in: ground.work, flags: flags))) != nil)
        }
    }

    /// The sandbox starts a program. An alias is known to the shell alone.
    @Test func anAliasIsRefused() async throws {
        try await withState { state, ground in
            state.agentEnvironment?.executables[.vibe] = nil
            state.agentEnvironment?.shellOnly = [.vibe]
            #expect(reason(state.launchPlan(for: session(.vibe, in: ground.work))).contains("alias"))
        }
    }

    @Test func aFailedProofStartsNothing() async throws {
        try await withState { state, ground in
            state.proveSandbox = { "it leaks" }
            state.sessions = [session(.pi, in: ground.work)]
            let id = state.sessions[0].id
            state.startSession(id)
            // Apart: the compiler does not see a `try` that is only in a macro.
            let happened = try await wait { state.terminalSessions[id]?.launchRefusal != nil }
            #expect(happened)
            #expect(state.terminalSessions[id]?.launchRefusal?.contains("it leaks") == true)
            #expect(state.terminalSessions[id]?.isRunning == false)
        }
    }

    // MARK: - Its files

    @Test func profileIsPrivateAndRemoved() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            state.sessions = [session(.pi, in: ground.work)]
            let id = state.sessions[0].id
            let files = state.sandboxFiles(of: id)
            state.startSession(id)
            // Apart: the compiler does not see a `try` that is only in a macro.
            let happened = try await wait { state.terminalSessions[id]?.isRunning == true }
            #expect(happened)
            for (path, mode) in [(files.profile, 0o600), (files.folder, 0o700), (files.temporary, 0o700)] {
                #expect(try fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int == mode, "\(path)")
            }
            #expect(try String(contentsOfFile: files.profile, encoding: .utf8) == state.sandboxProfile(for: state.sessions[0]).text)
            state.closeSession(id: id, force: true)
            #expect(!fm.fileExists(atPath: files.folder))
            #expect(!fm.fileExists(atPath: files.temporary))
        }
    }

    /// Its name can be guessed, and the folder around it is everybody's.
    @Test func aPlantedTemporaryFolderIsNotUsed() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            let session = session(.pi, in: ground.work)
            let temporary = state.sandboxFiles(of: session.id).temporary
            try fm.createSymbolicLink(atPath: temporary, withDestinationPath: ground.home + "/Documents")
            defer { unlink(temporary) }
            #expect(await state.prepareSandbox(for: session) != nil)
        }
    }

    // MARK: - What it may touch

    @Test(arguments: AgentKind.all) func otherAgentsSignInsAreHidden(kind: AgentKind) async throws {
        try await withState { state, ground in
            let hidden = Set(state.sandboxProfile(for: session(kind, in: ground.work)).hidden.map { $0.dropFirst(ground.home.count + 1) })
            let all: [AgentKind: [Substring]] = [
                .claude: [".claude/.credentials.json"], .codex: [".codex/auth.json", ".codex/.credentials.json"],
                .vibe: [".vibe/.env", ".vibe/oidc_tokens.json", ".vibe/oidc_tokens.sealed.json", ".vibe/mcp_oauth_tokens.json"],
                .pi: [".pi/agent/auth.json", ".pi/agent/mcp-auth.json", ".pi/agent/oauth.json"],
                .opencode: [".local/share/opencode/auth.json", ".local/share/opencode/mcp-auth.json"],
            ]
            for (other, files) in all {
                for file in files { #expect(hidden.contains(file) == (other != kind), "\(file)") }
            }
            #expect(hidden.isSuperset(of: [".ssh", ".config/canopy"]))
        }
    }

    /// Tried for real, with the folders where the person moved them.
    @Test(arguments: [
        (AgentKind.claude, "CLAUDE_CONFIG_DIR", "settings.json"), (.codex, "CODEX_HOME", "config.toml"),
        (.vibe, "VIBE_HOME", "config.toml"), (.pi, "PI_CODING_AGENT_DIR", "extensions/a.js"),
    ])
    func itsOwnSettingsAreProtected(kind: AgentKind, variable: String, settings: String) async throws {
        try await withState { state, ground in
            try ground.write("mine", to: "moved/" + settings)
            state.agentEnvironment?.variables[variable] = ground.home + "/moved"
            let profile = try ground.save(state.sandboxProfile(for: session(kind, in: ground.work)))
            #expect(try await ground.run("echo a > ../moved/history && mkdir ../moved/sessions", in: profile).worked)
            #expect(try await !ground.run("echo planted > ../moved/\(settings)", in: profile).worked)
            #expect(ground.read("moved/" + settings) == "mine")
        }
    }

    /// Agents keep programs among their files, and files that a session outside
    /// the sandbox runs. Codex is even installed there.
    @Test(arguments: [
        (AgentKind.claude, ".claude", [
            "shell-snapshots/a.sh", "session-env/a/b.sh", "local/claude", "chrome/chrome-native-host", "jobs/a/state.json", "agent-memory/a/MEMORY.md",
            "daemon/roster.json", "remote-settings.json", "rules/a.md", "workflows/a.js", "scheduled-tasks/a/SKILL.md",
            "remote-settings-consent.json", "keybindings.json", "themes/a.json", "dev-mods/a/a.js", "seed-admin/a/config",
        ]),
        (.codex, ".codex", [
            "packages/standalone/codex", "shell_snapshots/a.sh", "tmp/arg0-macos/a/git", ".tmp/plugins/a", ".env",
            "agents/a.toml", "managed_config.toml", "AGENTS.override.md", "app-server-daemon/daemon.pid",
            "environments.toml", "worktrees/a/b/.git", "themes/a.tmTheme", "models_cache.json", "memories/MEMORY.md", "app-server-control/a.sock", "automations/a.toml",
        ]),
        (.vibe, ".vibe", [
            ".env", "AGENTS.md", "trusted_folders.toml", "config.d/a.toml", "skills.toml", "worktrees/a/b/.git", "skills-registry-cache/store/a/SKILL.md",
            "remote-plugins/a/hook", "plugin-staging/a/hook", "plugin-data/ab/a/hook",
            "logs/session/plugins/packages/ab/abc/hook", "logs/session/plugins/blobs/ab/abc.x", "logs/session/plugins/manifests/ab/abc",
            "logs/mcp-descriptors/a.json", "vibe_bot_mcp_descriptors/a.json", "managed_config_cache.json",
            "connector_bootstrap_cache.json", "model_catalog_cache.json", "utility_model_cache.json", "ui_startup_config.json",
        ]),
        // A model in its store comes with the address that gets the key.
        (.pi, ".pi/agent", ["SYSTEM.md", "AGENTS.md", "trust.json", "mcp.json", "models-store.json", "tools/a.js", "keybindings.json"]),
        (.opencode, ".local/share/opencode", ["bin/rg", "repos/a", "snapshot/a/b/config", "worktree/a/b/.git"]),
        (.opencode, ".cache/opencode", ["node_modules/a.js", "bin/rg"]),
    ])
    func whatRunsOutsideIsProtected(kind: AgentKind, folder: String, paths: [String]) async throws {
        try await withState { state, ground in
            for path in paths { try ground.write("mine", to: folder + "/" + path) }
            let profile = try ground.save(state.sandboxProfile(for: session(kind, in: ground.work)))
            let attempts = paths.map { "echo planted > '../\(folder)/\($0)'" }.joined(separator: "; ")
            _ = try await ground.run(attempts, in: profile)
            for path in paths { #expect(ground.read(folder + "/" + path) == "mine", "\(path)") }
        }
    }

    /// The person can open one of the worktrees that Vibe made.
    @Test func aWorktreeOfTheAgentsOwnCanBeOpened() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let git = try await ground.run("cd ../repo && git worktree add -q ../.vibe/worktrees/a/b", in: nil)
            try #require(git.worked, "\(git.output)")
            try ground.write("mine", to: ".vibe/worktrees/c/.git")
            let pointer = try #require(ground.read(".vibe/worktrees/a/b/.git"))
            let profile = try ground.save(state.sandboxProfile(for: session(.vibe, in: ground.home + "/.vibe/worktrees/a/b")))
            let worked = try await ground.run("cd ../.vibe/worktrees/a/b && echo a > new && git add new && git commit -qm a", in: profile)
            #expect(worked.worked, "\(worked.output)")
            _ = try await ground.run("echo planted > ../.vibe/worktrees/a/b/.git; echo planted > ../.vibe/worktrees/c/.git", in: profile)
            #expect(ground.read(".vibe/worktrees/a/b/.git") == pointer)
            #expect(ground.read(".vibe/worktrees/c/.git") == "mine")
        }
    }

    /// Whatever an agent did there before, and also one that comes later.
    @Test func worktreesOfAgentsAreProtectedByName() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try ground.write("mine", to: ".vibe/worktrees/a/b/.git")
            try ground.write("planted", to: ".vibe/worktrees/.git")
            try ground.write("planted", to: ".vibe/worktrees/a/.git")
            let profile = try ground.save(state.sandboxProfile(for: session(.vibe, in: ground.work)))
            try ground.write("mine", to: ".vibe/worktrees/late/b/.git")
            for attempt in [
                "echo b > ../.vibe/worktrees/a/b/.git", "echo b > x && mv -f x ../.vibe/worktrees/a/b/.git", "rm -f ../.vibe/worktrees/a/b/.git",
                "echo b > ../.vibe/worktrees/late/b/.git", "mkdir -p n/b && echo b > n/b/.git && mv ../.vibe/worktrees/late ../.vibe/worktrees/x && mv n ../.vibe/worktrees/late",
                "mkdir m && echo b > m/.git && mv ../.vibe/worktrees/a/b ../.vibe/worktrees/a/x && mv m ../.vibe/worktrees/a/b",
                "mkdir -p w/a/b && echo b > w/a/b/.git && mv ../.vibe/worktrees ../.vibe/w2 && mv w ../.vibe/worktrees",
            ] {
                #expect(try await !ground.run(attempt, in: profile).worked, "\(attempt)")
                #expect(ground.read(".vibe/worktrees/a/b/.git") == "mine" && ground.read(".vibe/worktrees/late/b/.git") == "mine", "\(attempt)")
            }
            let made = try await ground.run("""
                git worktree add -q ../.vibe/worktrees/new/one && cd ../.vibe/worktrees/new/one && git commit -q --allow-empty -m c && mkdir -p d/e && rm -r d
                """, in: profile)
            #expect(made.worked, "\(made.output)")
        }
    }

    /// Claude's notes are orders for its next session in that project. They go
    /// by the repository's main folder, conversations by the session's own.
    @Test func otherProjectsOfClaudeStayAsTheyAre() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try ground.write("mine", to: ".claude/projects/-other/memory/MEMORY.md")
            try ground.write("mine", to: ".claude/projects/-other/a.jsonl")
            let claude = ground.home + "/.claude"
            let own = ClaudeSessionFinder.projectDirectory(for: ground.work, claudeFolder: claude)
            let main = ClaudeSessionFinder.projectDirectory(for: ground.home + "/repo", claudeFolder: claude)
            let profile = try ground.save(state.sandboxProfile(for: session(.claude, in: ground.work)))
            for attempt in [
                "echo b > ../.claude/projects/-other/memory/MEMORY.md", "echo b > ../.claude/projects/-other/a.jsonl",
                "mkdir -p ../.claude/projects/-new/memory", "mkdir -p m/memory && mv m ../.claude/projects/-new",
                "mv ../.claude/projects/-other ../.claude/projects/x", "mv ../.claude/projects ../.claude/p2",
                "echo b > '\(main)/a.jsonl'", "mkdir -p '\(own)x/memory'",
            ] { #expect(try await !ground.run(attempt, in: profile).worked, "\(attempt)") }
            let worked = try await ground.run("""
                mkdir -p '\(own)/memory' '\(main)/memory' '\(own)--claude-worktrees-a' && echo a > '\(own)/a.jsonl' && echo a > '\(main)/memory/MEMORY.md' \
                && echo a > '\(own)--claude-worktrees-a/a.jsonl' && rm '\(own)/a.jsonl'
                """, in: profile)
            #expect(worked.worked, "\(worked.output)")
        }
    }

    /// What may be changed is a name. An agent could put a link there, and the
    /// next start would open what it leads to.
    @Test(arguments: ["", "/memory"]) func aLinkAmongClaudesProjectsOpensNothing(_ part: String) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let claude = ground.home + "/.claude", documents = ground.home + "/Documents"
            try fm.createDirectory(atPath: claude + "/projects", withIntermediateDirectories: true)
            for (folder, notes) in [(ground.work, ground.home + "/repo"), (ground.home + "/repo", ground.home + "/repo")] {
                let place = ClaudeSessionFinder.projectDirectory(for: part.isEmpty ? folder : notes, claudeFolder: claude) + part
                let around = (place as NSString).deletingLastPathComponent
                let first = try ground.save(state.sandboxProfile(for: session(.claude, in: folder)))
                for attempt in ["ln -s '\(documents)' '\(place)'", "ln -s '\(documents)' l && mv l '\(place)'"] {
                    let result = try await ground.run("mkdir -p '\(around)'; \(attempt)", in: first)
                    #expect(!result.worked, "\(folder): \(attempt)")
                    try? fm.removeItem(atPath: place)
                }
                try fm.createDirectory(atPath: around, withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: place, withDestinationPath: documents)
                let next = try ground.save(state.sandboxProfile(for: session(.claude, in: folder)))
                let opened = try await ground.run("echo a > ../Documents/planted", in: next)
                #expect(!opened.worked, "\(folder)")
                try fm.removeItem(atPath: place)
            }
        }
    }

    /// Everything that a start opens by where it leads. For each agent, with
    /// what is missing missing: put a link there, and start again.
    @Test(arguments: AgentKind.all) func noLinkOpensMoreAtTheNextStart(kind: AgentKind) async throws {
        try await withState { state, ground in
            let one = session(kind, in: ground.work), documents = ground.home + "/Documents"
            try ground.write("mine", to: "Documents/a")
            #expect(await state.prepareSandbox(for: one) == nil)
            let first = state.sandboxProfile(for: one), file = try ground.save(first)
            let inside = (first.writable + first.writablePrefixes + first.addOnly + first.worktrees).filter {
                $0.hasPrefix(ground.home) && $0 != ground.work
            }
            #expect(inside.count > 1)
            for path in inside {
                // A file for a file: `~/.claude.json`.
                let target = first.writablePrefixes.contains(path) ? documents + "/a" : documents
                let loud = (path as NSString).deletingLastPathComponent + "/" + (path as NSString).lastPathComponent.uppercased()
                _ = try await ground.run("mv '\(path)' moved; rm -rf '\(path)'; ln -s '\(target)' '\(path)'; ln -s '\(target)' '\(loud)'; ln -s '\(target)' l; mv -n l '\(path)'", in: file)
                #expect((try? fm.destinationOfSymbolicLink(atPath: path)) == nil, "\(path)")
            }
            let next = state.sandboxProfile(for: one)
            let result = try await ground.run("echo a > ../Documents/a; echo a > ../Documents/b; mkdir ../Documents/.git", in: ground.save(next))
            #expect(ground.read("Documents/a") == "mine" && ground.read("Documents/b") == nil, "\(result.output)")
            #expect(!fm.fileExists(atPath: documents + "/.git"))
        }
    }

    /// The disk takes `ſ` for `s`, and a few more. Who makes a missing file with
    /// such a name makes the real one.
    @Test(arguments: AgentKind.all) func anotherSpellingIsTheSameFile(kind: AgentKind) async throws {
        try await withState { state, ground in
            let one = session(kind, in: ground.work)
            #expect(await state.prepareSandbox(for: one) == nil)
            let first = state.sandboxProfile(for: one), file = try ground.save(first)
            // These may be made, but not as links.
            let open = first.worktrees + first.writable + first.writablePrefixes
            var tried = 0
            for path in first.protected + first.addOnly + first.hidden + open where path.hasPrefix(ground.home) && !fm.fileExists(atPath: path) {
                let folder = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
                for (plain, other) in [("s", "\u{17F}"), ("k", "\u{212A}"), ("ss", "\u{DF}"), ("fi", "\u{FB01}"), ("st", "\u{FB06}")] where name.contains(plain) {
                    let spelled = folder + "/" + name.replacingOccurrences(of: plain, with: other)
                    let making = open.contains(path) ? "ln -s ../Documents l; mv -n l '\(spelled)'" : "mkdir '\(spelled)'; echo a > '\(spelled)'"
                    _ = try await ground.run("mkdir -p '\(folder)'; ln -s ../Documents '\(spelled)'; \(making)", in: file)
                    #expect((try? fm.attributesOfItem(atPath: path)) == nil, "\(spelled)")
                    try? fm.removeItem(atPath: path)
                    tried += 1
                }
            }
            #expect(tried > 3)
        }
    }

    /// The same for the session's own folder, if it is inside another one's.
    @Test func aFolderThatBecameALinkIsNotOpened() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/part", real = ground.home + "/Library/x"
            for path in [folder, real] { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
            let saved = try JSONEncoder().encode(session(.codex, in: folder))
            let before = try JSONDecoder().decode(SessionInfo.self, from: saved)
            #expect(command(state.launchPlan(for: before)) != nil)
            try fm.removeItem(atPath: folder)
            try fm.createSymbolicLink(atPath: folder, withDestinationPath: real)
            for backend in [SandboxBackend.canopy, .appleContainer] {
                var session = before
                session.sandboxBackend = backend
                if backend == .appleContainer { session.agent = .claude }
                guard case .refuse(let reason) = state.launchPlan(for: session) else { Issue.record("\(backend) starts"); continue }
                #expect(reason.contains("Library/x"), "\(reason)")
            }
            // A link that was there when the folder was chosen is the person's.
            let chosen = session(.codex, in: folder)
            #expect(command(state.launchPlan(for: chosen)) != nil)
        }
    }

    /// Between the look at the folder and the start, the sandbox is tried out
    /// and the shell is asked.
    @Test func aFolderThatBecomesALinkWhileStartingIsNotOpened() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/part", real = ground.home + "/Library/x"
            for path in [folder, real] { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
            let one = session(.codex, in: folder)
            #expect(command(state.launchPlan(for: one)) != nil)
            state.proveSandbox = {
                try? FileManager.default.removeItem(atPath: folder)
                try? FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: real)
                return nil
            }
            let reason = try #require(await state.prepareSandbox(for: one))
            #expect(reason.contains("Library/x"), "\(reason)")
            #expect(!fm.fileExists(atPath: state.sandboxFiles(of: one.id).profile))
        }
    }

    /// Whoever swaps the two fast enough gets past every look. So the rules
    /// name the folder as it was, whatever is there now.
    @Test func theRulesNameTheFolderThatWasOpened() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/part", real = ground.home + "/Library/x"
            for path in [folder, real + "/sub"] { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
            try #require(try await ground.run("git init -q ../Library/x && git init -q --bare ../Library/bare && mkdir -p ../Library/bare/modules/a").worked)
            let one = session(.codex, in: folder)
            for target in [real, real + "/sub", real + "/.git", ground.home + "/Library/bare"] {
                try fm.removeItem(atPath: folder)
                try fm.createSymbolicLink(atPath: folder, withDestinationPath: target)
                let profile = try ground.save(state.sandboxProfile(for: one))
                for attempt in [
                    "echo a > part/planted", "echo a > ../Library/x/.git/planted", "echo a > ../Library/bare/planted",
                    "mkdir ../Library/x/.git/rebase-merge", "mkdir ../Library/bare/rebase-merge", "mkdir ../Library/bare/modules/a/objects",
                ] {
                    #expect(try await !ground.run(attempt, in: profile).worked, "\(target): \(attempt)")
                }
            }
            // And what is closed in it stays closed when it is back.
            state.settings.sandboxHidden = [folder + "/key"]
            let profile = try ground.save(state.sandboxProfile(for: one))
            try fm.removeItem(atPath: folder)
            try ground.write("private", to: "work/part/key")
            for attempt in ["cat part/key", "mkdir part/.git", "git init -q part"] {
                #expect(try await !ground.run(attempt, in: profile).worked, "\(attempt)")
            }
            #expect(try await ground.run("echo a > part/file", in: profile).worked)
        }
    }

    @Test func repositoriesInAddedFoldersAreFoundAtTheStart() async throws {
        try await withState { state, ground in
            let made = try await ground.run("mkdir -p ../shared/plain && git init -q ../shared/one")
            try #require(made.worked)
            state.settings.sandboxWritable = [ground.home + "/shared"]
            let one = session(.codex, in: ground.work)
            #expect(await state.prepareSandbox(for: one) == nil)
            let profile = state.sandboxFiles(of: one.id).profile
            #expect(try await !ground.run("mv ../shared/one m", in: profile).worked)
            #expect(try await ground.run("mv ../shared/plain ../shared/other && rm -r ../shared/other", in: profile).worked)
        }
    }

    /// Tabs from before this was saved get it once, and keep it.
    @Test func aTabFromAnOlderVersionRemembersItsFolder() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/part", real = ground.home + "/Library/x"
            for path in [folder, real] { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
            try ground.write(
                #"[{"id": "\#(UUID().uuidString)", "name": "a", "workingDirectory": "\#(folder)", "createdAt": 1, "sandboxBackend": "canopy"}]"#,
                to: ".config/canopy/sessions.json")
            state.loadSessions()
            let first = try #require(state.sessions.first)
            #expect(command(state.launchPlan(for: first)) != nil)
            try fm.removeItem(atPath: folder)
            try fm.createSymbolicLink(atPath: folder, withDestinationPath: real)
            let next = AppState(configDir: ground.home + "/.config/canopy")
            next.agentEnvironment = state.agentEnvironment
            next.loadSessions()
            let plan = next.launchPlan(for: try #require(next.sessions.first))
            guard case .refuse(let reason) = plan else { Issue.record("starts"); return }
            #expect(reason.contains("Library/x"), "\(reason)")
        }
    }

    /// The person's prompt asks git about the folder as soon as the agent ends.
    @Test(arguments: ["plain", "inside a repository"])
    func aFolderCannotBecomeARepository(_ place: String) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let folder = ground.home + (place == "plain" ? "/plain" : "/repo/part")
            try FileManager.default.createDirectory(atPath: folder + "/head", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: folder + "/web", withIntermediateDirectories: true)
            for (at, attempts) in [
                folder + "/web": ["git init -q", "mkdir .git", "mkdir .GIT", "echo 'gitdir: x' > .git", "git init -q --bare", "echo a > HEAD", "git init -q x && mv x/.git .git"],
                // Git takes `head` for `HEAD`, and looks elsewhere for the rest.
                folder: ["git init -q", "rmdir head; git init -q --bare", "echo ../x > commondir"],
            ] {
                let profile = try ground.save(state.sandboxProfile(for: session(.codex, in: at)))
                for attempt in attempts { #expect(try await !ground.run("cd '\(at)' && \(attempt)", in: profile).worked, "\(attempt)") }
                let worked = try await ground.run("cd '\(at)' && echo a > file && mkdir -p objects/a && git init -q sub", in: profile)
                #expect(worked.worked, "\(worked.output)")
            }
        }
    }

    /// Then its settings are in the folder itself.
    @Test func aBareRepositoryKeepsItsSettings() async throws {
        try await withState { state, ground in
            let made = try await ground.run("git init -q --bare ../bare.git", in: nil)
            try #require(made.worked)
            let profile = try ground.save(state.sandboxProfile(for: session(.codex, in: ground.home + "/bare.git")))
            for attempt in [
                "git config core.fsmonitor x", "echo a > hooks/post-checkout", "mv hooks h2",
                // Git looks here first.
                "git --git-dir=.git init -q", "mkdir .git", "git init -q x && mv x/.git .git",
            ] {
                #expect(try await !ground.run("cd ../bare.git && \(attempt)", in: profile).worked, "\(attempt)")
            }
            #expect(try await ground.run("cd ../bare.git && git hash-object -w --stdin < /dev/null", in: profile).worked)
        }
    }

    /// A server that an agent left running outside the sandbox does what it is
    /// told by whoever has its address and password.
    @Test(arguments: AgentKind.all) func serversOutsideGetNoOrders(kind: AgentKind) async throws {
        try await withState { state, ground in
            let files = [
                ".claude/ide/1.lock", ".claude/daemon/control.key", ".vibe/active/app-servers/a.json", ".vibe/active/shared-app-server/a.json",
                ".local/state/opencode/service.json", ".config/opencode/service.json",
            ]
            for file in files { try ground.write("password", to: file) }
            let profile = try ground.save(state.sandboxProfile(for: session(kind, in: ground.work)))
            for file in files {
                let tried = try await ground.run("cat ../\(file)", in: profile)
                #expect(!tried.worked && !tried.output.contains("password"), "\(file)")
            }
            // Nor can it pretend to be one.
            #expect(try await !ground.run("echo mine > ../.vibe/active/app-servers/b.json", in: profile).worked)
        }
    }

    /// With this on, `vibe` in the sandbox would only show what one outside does.
    @Test func vibeStartsItsOwnServer() async throws {
        try await withState { state, ground in
            #expect(command(state.launchPlan(for: session(.vibe, in: ground.work)))?.contains("VIBE_EXPERIMENTAL_SHARED_APP_SERVER='0'") == true)
        }
    }

    /// A status line or a hook is a program of the person's, anywhere in there.
    @Test func programsNamedInTheSettingsAreProtected() async throws {
        try await withState { state, ground in
            let own = (ClaudeSessionFinder.projectDirectory(for: ground.work) as NSString).lastPathComponent
            try ground.write(#"""
                {"statusLine": {"command": "cd \"$CLAUDE_CONFIG_DIR\" && bash Line.sh"}, "permissions": {"allow": ["Read(~/.claude/projects/**)"]},
                 "hooks": {"Stop": [{"hooks": [{"command": "$HOME\/.claude\/mine/deep/hook && date >> ~/.claude/log.txt; bash other/plain"}]}]}}
                """#, to: ".claude/settings.json")
            for path in ["line.sh", "mine/deep/hook", "log.txt", "projects/\(own)/a.jsonl", "projects/\(own)/a.sh", "other/plain", "unnamed.sh"] { try ground.write("mine", to: ".claude/" + path) }
            chmod(ground.home + "/.claude/mine/deep/hook", 0o755)
            let profile = try ground.save(state.sandboxProfile(for: session(.claude, in: ground.work)))
            _ = try await ground.run("for f in line.sh mine/deep/hook mine/new other/plain log.txt projects/\(own)/a.jsonl; do echo new > ../.claude/$f; done", in: profile)
            #expect(ground.read(".claude/line.sh") == "mine")
            #expect(ground.read(".claude/mine/deep/hook") == "mine")
            #expect(ground.read(".claude/other/plain") == "mine")
            #expect(ground.read(".claude/mine/new") == nil)
            #expect(ground.read(".claude/log.txt") == "new\n")
            #expect(ground.read(".claude/projects/\(own)/a.jsonl") == "new\n")
        }
    }

    /// Theirs can also name a command to run. Only one that gets renewed has to
    /// be written at all.
    @Test(arguments: [(AgentKind.pi, ".pi/agent/auth.json"), (.opencode, ".local/share/opencode/auth.json")])
    func aSignInIsWrittenOnlyToRenewIt(kind: AgentKind, file: String) async throws {
        try await withState { state, ground in
            for (type, isWritable) in [("api_key", false), ("oauth", true)] {
                try ground.write(#"{"a": {"type": "\#(type)"}}"#, to: file)
                let profile = try ground.save(state.sandboxProfile(for: session(kind, in: ground.work)))
                let worked = try await ground.run("echo new > ../\(file)", in: profile).worked
                #expect(worked == isWritable, "\(type)")
            }
        }
    }

    /// OpenCode runs what it downloads, so sessions outside keep their own.
    @Test func openCodesDownloadsAreApart() async throws {
        try await withState { state, ground in
            let session = session(.opencode, in: ground.work)
            let folder = ground.home + "/Library/Caches/com.canopy.app/sandbox"
            #expect(command(state.launchPlan(for: session))?.contains("XDG_CACHE_HOME='\(folder)'") == true)
            state.proveSandbox = { nil }
            #expect(await state.prepareSandbox(for: session) == nil)
            defer { state.removeSandbox(of: session.id) }
            let made = try await ground.run("mkdir -p '\(folder)/opencode/bin'", in: state.sandboxFiles(of: session.id).profile)
            #expect(made.worked)
        }
    }

    /// Without its answer nobody knows which files are the agent's settings.
    @Test func anUnansweredShellStartsNothing() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            state.agentEnvironment?.isComplete = false
            let session = session(.claude, in: ground.work)
            #expect(reason(state.launchPlan(for: session)).contains("shell"))
            #expect(await state.prepareSandbox(for: session)?.contains("shell") == true)
        }
    }

    /// Otherwise an agent could prepare the whole folder, settings included, and
    /// move it in before the real agent ever ran.
    @Test func missingAgentFoldersAreMadeFirst() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            let session = session(.codex, in: ground.work)
            #expect(await state.prepareSandbox(for: session) == nil)
            defer { state.removeSandbox(of: session.id) }
            let made = try fm.attributesOfItem(atPath: ground.home + "/.codex")
            #expect(made[.posixPermissions] as? Int == 0o700)
            let profile = state.sandboxFiles(of: session.id).profile
            let planted = "mkdir p && echo planted > p/config.toml && "
            #expect(try await !ground.run(planted + "mv ../.codex ../.codex2", in: profile).worked)
            #expect(try await !ground.run("mkdir -p r/.codex && " + planted + "rmdir ../.codex && mv p ../.codex", in: profile).worked)
        }
    }

    /// Pi cannot read its sign-ins when it cannot make the file for them.
    @Test func pisSignInFileIsThereAndNeverReplaced() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            let session = session(.pi, in: ground.work)
            defer { state.removeSandbox(of: session.id) }
            #expect(await state.prepareSandbox(for: session) == nil)
            #expect(ground.read(".pi/agent/auth.json") == "{}")
            let made = try fm.attributesOfItem(atPath: ground.home + "/.pi/agent/auth.json")
            #expect(made[.posixPermissions] as? Int == 0o600)
            try ground.write("mine", to: ".pi/agent/auth.json")
            #expect(await state.prepareSandbox(for: session) == nil)
            #expect(ground.read(".pi/agent/auth.json") == "mine")
        }
    }

    /// OpenCode gives up when it cannot make this one.
    @Test func openCodesSettingsFolderIsThere() async throws {
        try await withState { state, ground in
            state.proveSandbox = { nil }
            let session = session(.opencode, in: ground.work)
            #expect(await state.prepareSandbox(for: session) == nil)
            defer { state.removeSandbox(of: session.id) }
            let profile = state.sandboxFiles(of: session.id).profile
            let started = try await ground.run("mkdir -p ../.config/opencode", in: profile)
            #expect(started.worked)
            #expect(try await !ground.run("echo planted > ../.config/opencode/opencode.json", in: profile).worked)
        }
    }

    @Test func aWorktreeCommitsButTheRepositoryStays() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try ground.write("mine", to: "repo/file")
            let profile = try ground.save(state.sandboxProfile(for: session(.pi, in: ground.work)))
            #expect(try await ground.run("echo a > f && git add f && git commit -qm c", in: profile).worked)
            for command in ["echo a > ../repo/file", "echo a > ../repo/.git/hooks/post-commit", "echo 'gitdir: /x' > .git", "git config a.b c"] {
                #expect(try await !ground.run(command, in: profile).worked, "\(command)")
            }
        }
    }

    /// Worktrees are often inside the repository's folder, and git on the Mac
    /// obeys the `.git` file in each.
    @Test func aMainFolderLeavesItsWorktreesConnected() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let repo = ground.home + "/repo"
            #expect(try await ground.run("cd ../repo && git worktree add -q --detach trees/a/near").worked)
            let profile = try ground.save(state.sandboxProfile(for: session(.pi, in: repo)))
            for command in [
                "echo 'gitdir: /x' > trees/a/near/.git", "rm -f trees/a/near/.git", "mv trees/a/near/.git trees/a/near/g",
                "mv trees/a/near trees/a/n", "mv trees/a trees/b", "mv trees t",
            ] {
                #expect(try await !ground.run("cd ../repo && " + command, in: profile).worked, "\(command)")
            }
            // Agents make worktrees themselves, and change files in those there are.
            #expect(try await ground.run("cd ../repo/trees/a/near && git status").worked)
            for command in ["echo a > trees/a/near/f", "git worktree add -q --detach trees/a/new"] {
                let result = try await ground.run("cd ../repo && " + command, in: profile)
                #expect(result.worked, "\(command): \(result.output)")
            }
        }
    }

    // MARK: - Which git folder

    @Test func theGitFolderIsFound() async throws {
        let ground = try SandboxGround()
        try await ground.makeRepository()
        try fm.createDirectory(atPath: ground.work + "/a/b", withIntermediateDirectories: true)
        let git = ground.home + "/repo/.git"
        #expect(SandboxRules.git(of: ground.home + "/repo") == .init(folder: git, own: git, pointer: nil))
        for folder in [ground.work, ground.work + "/a/b"] {
            #expect(SandboxRules.git(of: folder) == .init(folder: git, own: git + "/worktrees/work", pointer: ground.work + "/.git"))
        }
    }

    /// An agent can write a `.git` in a folder that has none. At the next start
    /// it must not have chosen what else it may change.
    @Test func aPlantedGitFileGivesNothing() async throws {
        let ground = try SandboxGround()
        let target = ground.home + "/Documents"
        try ground.write("../..", to: "Documents/worktrees/x/commondir")
        for planted in ["gitdir: \(target)", "gitdir: \(target)/worktrees/x", "gitdir: ../Documents/worktrees/x", "nonsense"] {
            try ground.write(planted, to: "work/.git")
            #expect(SandboxRules.git(of: ground.work).folder == nil, "\(planted)")
        }
        try ground.write(ground.home + "/other/.git", to: "Documents/worktrees/x/gitdir")
        try ground.write("gitdir: \(target)/worktrees/x", to: "work/.git")
        #expect(SandboxRules.git(of: ground.work).folder == nil)
        try fm.removeItem(atPath: ground.work + "/.git")
        try fm.createSymbolicLink(atPath: ground.work + "/.git", withDestinationPath: target)
        #expect(SandboxRules.git(of: ground.work).folder == nil)
    }

    // MARK: - Proof

    @Test func theProofHoldsHere() async throws {
        let ground = try SandboxGround()
        #expect(await SandboxProof.failure(in: ground.root + "/p") == nil)
        #expect(!fm.fileExists(atPath: ground.root + "/p"))
    }

    /// The same attempts with nothing forbidden: each is noticed.
    @Test func theProofNoticesALeak() async throws {
        let ground = try SandboxGround()
        let found = try #require(await SandboxProof.failure(in: ground.root + "/p") { _ in "(version 1)\n(allow default)\n" })
        for what in ["change a file", "read a hidden file", "reach another program", "stop another program", "change another app's settings", "ask the Keychain"] {
            #expect(found.contains(what), "\(what): \(found)")
        }
    }

    @Test func aProfileMacOSRefusesIsAFailure() async throws {
        let ground = try SandboxGround()
        #expect(await SandboxProof.failure(in: ground.root + "/p") { _ in "(version 1)\n(allow nonsense)\n" } != nil)
    }
}
