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

    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? { nil }

    /// `--standalone`: without it every tab shares one background server, which
    /// runs in the folder and sandbox of whichever tab started it.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, "--standalone", flags, id.map { "--session \($0)" })
        case .resume(let id): line(launcher, "--standalone", flags, "--session \(id)")
        }
    }
}
