import Foundation

struct VibeAdapter: AgentAdapter {
    let kind = AgentKind.vibe
    let displayName = "Vibe"
    let executable = "vibe"
    let installCommand = "brew install mistral-vibe"

    func newConversationId(for session: UUID) -> String? { session.uuidString.lowercased() }

    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? {
        FileManager.default.fileExists(atPath: Self.conversationFolder(id, in: environment))
    }

    static func conversationFolder(_ id: String, in environment: AgentEnvironment) -> String {
        (environment.folder(.vibe) as NSString).appendingPathComponent("logs/session/unified/\(id.lowercased())")
    }

    /// `vibe-app-server`, one for each Vibe. See `buildEnvironment` for that.
    var hasServer: Bool { true }

    /// It locks the conversation it is on: `logs/session/active/<id>.lock`.
    func conversationId(openFiles: [String]) -> String? {
        let locked = Set(openFiles.filter { $0.contains("/active/") && $0.hasSuffix(".lock") }
            .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            .filter(isValidId))
        return locked.count == 1 ? locked.first : nil
    }

    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, flags, id.map { "--session-id \($0)" })
        case .resume(let id): line(launcher, flags, "--resume \(id)")
        }
    }

    func ownFiles(in environment: AgentEnvironment) -> AgentFiles {
        let folder = environment.folder(.vibe)
        // Of plugins, and what they installed for themselves. A session makes
        // the missing ones when it starts.
        let copies = ["packages", "blobs", "manifests"].map { folder.appendingPath("logs/session/plugins/" + $0) }
            + [folder.appendingPath("plugin-data")]
        return AgentFiles(
            state: [folder],
            protected: [
                "config.toml", "config.d", "hooks.toml", "skills.toml", "skills", "skills-registry-cache", "tools", "agents",
                "prompts", "AGENTS.md", ".env", "trusted_folders.toml", "ui_startup_config.json",
                "plugins", "remote-plugins", "plugin-staging",
                // What it was told by the organization, and by servers about models and tools.
                "managed_config_cache.json", "connector_bootstrap_cache.json", "model_catalog_cache.json",
                "utility_model_cache.json", "vibe_bot_mcp_descriptors", "logs/mcp-descriptors",
            ].map(folder.appendingPath),
            addOnly: copies,
            worktrees: [folder.appendingPath("worktrees")],
            data: ["logs"],
            credentials: [".env", "oidc_tokens.json", "oidc_tokens.sealed.json", "mcp_oauth_tokens.json"].map(folder.appendingPath),
            servers: [folder.appendingPath("active")],
            needed: copies + [folder.appendingPath("logs/mcp-descriptors")])
    }

    /// It asks whether to trust a new folder and saves the answer where the
    /// sandbox does not let it. And it can leave the work to a server that other
    /// windows started, outside the sandbox. The terminal turns that off too, but
    /// the shell's startup files can turn it on again.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        .run(flags: flag(["--trust"], in: flags) == nil ? line("--trust", flags) : flags,
             environment: ["VIBE_EXPERIMENTAL_SHARED_APP_SERVER": "0"])
    }
}
