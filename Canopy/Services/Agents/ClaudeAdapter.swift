import Foundation

struct ClaudeAdapter: AgentAdapter {
    let kind = AgentKind.claude
    let displayName = "Claude"
    let executable = "claude"
    let installCommand = "brew install --cask claude-code"
    let reportedName = "claude-code"

    /// The tab's own id, already stable and saved.
    func newConversationId(for session: UUID) -> String? { session.uuidString }

    /// `claude --resume` with an unknown id prints an error and exits.
    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? {
        FileManager.default.fileExists(atPath: ClaudeTranscriptLoader.sessionFilePath(
            workingDirectory: folder, sessionId: id, claudeFolder: environment.folder(.claude)))
    }

    /// `--session-id` and `--resume` exclude each other. The launcher comes
    /// first and whole: with a sandbox it is far more than `claude`.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, id.map { "--session-id \($0)" }, flags)
        case .resume(let id): line(launcher, "--resume \(id)", flags)
        }
    }

    /// `.claude.json` holds the sign-in state and has to stay writable, with
    /// the lock and the copies beside it.
    func ownFiles(in environment: AgentEnvironment) -> AgentFiles {
        let folder = environment.folder(.claude)
        return AgentFiles(
            state: [folder], statePrefixes: [environment.home.appendingPath(".claude.json")],
            protected: [
                "settings.json", "settings.local.json", "hooks", "plugins", "commands", "agents", "skills",
                "output-styles", "CLAUDE.md", "agent-memory", "rules", "workflows", "scheduled-tasks", "remote-settings.json",
                "remote-settings-consent.json", "keybindings.json", "themes", "dev-mods",
                // Every open session loads its shell from these.
                "shell-snapshots", "session-env",
                // Claude itself, what Chrome starts, and what its helper outside does next.
                "local", "chrome", "jobs", "daemon",
                // Repositories, and git runs what their settings say.
                "seed-admin",
            ].map(folder.appendingPath),
            data: ["projects", "sessions", "todos", "tasks", "plans", "file-history", "paste-cache", "debug", "backups", "teams"],
            credentials: [folder.appendingPath(".credentials.json")],
            servers: ["ide", "daemon/control.key"].map(folder.appendingPath),
            needed: [folder.appendingPath("projects")])
    }

    /// Conversations go by the session's folder, and by the worktrees that Claude
    /// makes in it. Notes go by the main folder of the repository, and are orders
    /// for the next session there.
    func perProject(folder: String, repository: String?, in environment: AgentEnvironment) -> SandboxProfile.PerProject? {
        let claude = environment.folder(.claude)
        let own = ClaudeSessionFinder.projectDirectory(for: folder, claudeFolder: claude)
        let notes = ClaudeSessionFinder.projectDirectory(for: repository ?? folder, claudeFolder: claude)
        // A long name ends with a hash that only Claude knows.
        let isCut = own.hasSuffix("-") && (own as NSString).lastPathComponent.count > 200
        return SandboxProfile.PerProject(
            folder: claude.appendingPath("projects"), own: [own, notes.appendingPath("memory")],
            ownPrefixes: [own + (isCut ? "" : "--claude-worktrees-")])
    }

    /// A sandbox cannot start another, so Claude's own has to be off, also when
    /// its settings turn it on.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        if flag(["--settings"], in: flags) != nil {
            return .refuse("Canopy's sandbox needs Claude's --settings flag for itself. Remove it from this session's Claude flags, and put those settings in .claude/settings.local.json in the folder.")
        }
        return .run(
            flags: line(#"--settings '{"sandbox":{"enabled":false}}'"#, flags),
            environment: ["CLAUDE_CODE_TMPDIR": temporary, "DISABLE_AUTOUPDATER": "1"])
    }
}
