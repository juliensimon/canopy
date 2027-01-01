import Foundation

struct CodexAdapter: AgentAdapter {
    let kind = AgentKind.codex
    let displayName = "Codex"
    let executable = "codex"
    let installCommand = "brew install --cask codex"

    /// Codex has no way to be given one.
    func newConversationId(for session: UUID) -> String? { nil }

    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? {
        Self.rollout(id, in: environment) != nil
    }

    /// `sessions/<year>/<month>/<day>/rollout-<time>-<id>.jsonl`, with `.zst`
    /// added once Codex has packed it.
    static func rollout(_ id: String, in environment: AgentEnvironment) -> String? {
        let root = (environment.folder(.codex) as NSString).appendingPathComponent("sessions")
        guard let files = FileManager.default.enumerator(atPath: root) else { return nil }
        let ending = "-\(id.lowercased()).jsonl"
        for case let file as String in files where file.contains("/rollout-") {
            if file.hasSuffix(ending) || file.hasSuffix(ending + ".zst") {
                return (root as NSString).appendingPathComponent(file)
            }
        }
        return nil
    }

    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new: line(launcher, flags)
        case .resume(let id): line(launcher, "resume \(id)", flags)
        }
    }
}
