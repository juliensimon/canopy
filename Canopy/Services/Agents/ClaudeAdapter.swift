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
}
