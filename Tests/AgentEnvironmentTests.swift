import Testing
import Foundation
@testable import Canopy

/// Canopy asks the login shell once which agents are installed and where they
/// keep their files. People's shells print greetings, start helpers and hang.
@Suite("Agent environment")
struct AgentEnvironmentTests {
    /// A home folder whose `.zshrc` is `rc`, with a `codex` in its `bin`.
    private func load(_ rc: String, deadline: TimeInterval = 20) async throws -> (AgentEnvironment, String) {
        let home = NSTemporaryDirectory() + "canopy-home-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: home + "/bin", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        try "#!/bin/sh\n".write(toFile: home + "/bin/codex", atomically: true, encoding: .utf8)
        chmod(home + "/bin/codex", 0o755)
        try ("export PATH=$HOME/bin:/usr/bin:/bin\n" + rc).write(toFile: home + "/.zshrc", atomically: true, encoding: .utf8)
        return (await AgentEnvironment.load(shell: "/bin/zsh", home: home, deadline: deadline), home)
    }

    @Test func talkativeShellIsUnderstood() async throws {
        let (found, home) = try await load(#"""
        echo "Welcome back!"; echo "path claude /not/real"
        alias vibe='vibe --fast'
        """#)
        #expect(found.isComplete)
        #expect(found.executables[.codex] == home + "/bin/codex")
        #expect(found.isInstalled(.codex))
        #expect(!found.isInstalled(.claude))
        // Only the shell can run an alias, but it can.
        #expect(found.isInstalled(.vibe))
        #expect(found.executables[.vibe] == nil)
    }

    @Test func backgroundProgramDoesNotBlockTheLookup() async throws {
        let started = Date()
        let (found, _) = try await load("sleep 25 &\n")
        #expect(found.isInstalled(.codex))
        #expect(Date().timeIntervalSince(started) < 15)
    }

    /// Nothing learned is not "nothing installed".
    @Test func hangingShellIsGivenUpOn() async throws {
        let started = Date()
        let (found, _) = try await load("sleep 25\n", deadline: 1)
        #expect(!found.isComplete)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    @Test func agentFoldersFollowTheirVariables() async throws {
        let (found, home) = try await load(#"""
        export CLAUDE_CONFIG_DIR="$HOME/my claude"
        export CODEX_HOME=/elsewhere/codex
        XDG_DATA_HOME=/not/exported
        """#)
        #expect(found.folder(.claude) == home + "/my claude")
        #expect(found.folder(.codex) == "/elsewhere/codex")
        #expect(found.folder(.vibe) == home + "/.vibe")
        #expect(found.folder(.pi) == home + "/.pi/agent")
        #expect(found.folder(.opencode) == home + "/.local/share/opencode")
    }
}
