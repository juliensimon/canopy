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

    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, flags, id.map { "--session-id \($0)" })
        case .resume(let id): line(launcher, flags, "--resume \(id)")
        }
    }
}
