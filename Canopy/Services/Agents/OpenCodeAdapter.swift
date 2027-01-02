import Foundation

struct OpenCodeAdapter: AgentAdapter {
    let kind = AgentKind.opencode
    let displayName = "OpenCode"
    let executable = "opencode"
    let installCommand = "brew install opencode"

    /// OpenCode's own shape: `ses_` and 26 letters or digits.
    func newConversationId(for session: UUID) -> String? {
        "ses_" + session.uuidString.lowercased().filter { $0 != "-" }.prefix(26)
    }

    func isValidId(_ id: String) -> Bool { id.wholeMatch(of: #/ses_[0-9A-Za-z]{10,64}/#) != nil }

    /// Its database has the conversations of all folders.
    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? {
        let path = Self.database(in: environment)
        guard FileManager.default.fileExists(atPath: path),
              let rows = try? SQLiteFile(path).rows("SELECT directory FROM session_v2 WHERE id = ?", [id]) else { return nil }
        return rows.contains { $0[0].map(SandboxBackend.realResolvedPath) == SandboxBackend.realResolvedPath(folder) }
    }

    /// `--standalone`: without it every tab shares one background server, which
    /// runs in the folder and sandbox of whichever tab started it.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, "--standalone", flags, id.map { "--session \($0)" })
        case .resume(let id): line(launcher, "--standalone", flags, "--session \(id)")
        }
    }

    /// Its settings are in a folder of their own.
    func ownFiles(in environment: AgentEnvironment) -> AgentFiles {
        let data = environment.folder(.opencode)
        func folder(_ variable: String, _ standard: String) -> String {
            (environment.variables[variable] ?? environment.home.appendingPath(standard)).appendingPath("opencode")
        }
        let settings = folder("XDG_CONFIG_HOME", ".config"), signIn = data.appendingPath("auth.json")
        let repositories = ["repos", "snapshot"].map(data.appendingPath)
        return AgentFiles(
            state: [data, folder("XDG_STATE_HOME", ".local/state"), downloads(environment)],
            // The last two hold repositories, and git runs what their settings
            // say. Without its snapshots it cannot undo changes to files.
            protected: [settings, data.appendingPath("bin")] + repositories + unlessRenewed(signIn),
            worktrees: [data.appendingPath("worktree")],
            credentials: [signIn, data.appendingPath("mcp-auth.json")],
            servers: [settings, folder("XDG_STATE_HOME", ".local/state")].map { $0.appendingPath("service.json") },
            needed: [settings] + repositories)
    }

    /// It runs what it downloads, so sessions in the sandbox have a folder of
    /// their own for that.
    private func downloads(_ environment: AgentEnvironment) -> String {
        environment.home.appendingPath("Library/Caches/com.canopy.app/sandbox")
    }

    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        // It talks to its own helper for commands through a socket. Where it
        // cannot reach that, every command takes 20 seconds longer.
        .run(flags: flags, environment: ["XDG_CACHE_HOME": downloads(environment), "OPENCODE_PTY_SOCKET_DIR": temporary])
    }
}
