import Foundation

struct PiAdapter: AgentAdapter {
    let kind = AgentKind.pi
    let displayName = "Pi"
    let executable = "pi"
    let installCommand = "brew install pi-coding-agent"

    func newConversationId(for session: UUID) -> String? { session.uuidString.lowercased() }

    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? { nil }

    /// The same flag opens a conversation and creates it.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, flags, id.map { "--session-id \($0)" })
        case .resume(let id): line(launcher, flags, "--session-id \(id)")
        }
    }
}
