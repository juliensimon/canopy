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
        return AgentFiles(
            state: [folder],
            protected: ["config.toml", "hooks.toml", "skills", "tools", "agents", "prompts", "plugins", "AGENTS.md", ".env", "trusted_folders.toml"]
                .map(folder.appendingPath),
            data: ["logs"],
            credentials: [folder.appendingPath(".env")])
    }

    /// It asks whether to trust a new folder and saves the answer where the
    /// sandbox does not let it.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        .run(flags: flag(["--trust"], in: flags) == nil ? line("--trust", flags) : flags, environment: [:])
    }
}
