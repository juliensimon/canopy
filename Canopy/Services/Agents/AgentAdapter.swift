import Foundation

/// What Canopy needs to know about one agent: how to launch it, which ids it
/// accepts, and where its files are. Everything else treats the five alike.
protocol AgentAdapter: Sendable {
    var kind: AgentKind { get }
    var displayName: String { get }
    /// The command, as typed.
    var executable: String { get }
    /// Shown to the user. Canopy never installs an agent.
    var installCommand: String { get }

    /// What it calls itself in its status reports.
    var reportedName: String { get }

    /// The id to give a new conversation. Nil when the agent picks its own.
    func newConversationId(for session: UUID) -> String?
    /// Ids come from saved files and from what programs print, and end up in a
    /// command typed into a shell.
    func isValidId(_ id: String) -> Bool
    /// Nil when it does not matter, because the agent creates a missing
    /// conversation under the id it is given.
    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool?
    /// Whether a program it starts has those files open in its place.
    var hasServer: Bool { get }
    /// The conversation an agent is on, from the files it has open.
    func conversationId(openFiles: [String]) -> String?
    /// What was written to in `folder` during a turn of this tab, if that was
    /// not `current`. Only for an agent that gives no other sign.
    func conversationIds(
        folder: String, writtenIn turn: ClosedRange<Date>, insteadOf current: String?, in environment: AgentEnvironment
    ) -> [String]
    /// Changes when the conversation does. Nil when nothing has been saved.
    func transcriptStamp(id: String, folder: String, in environment: AgentEnvironment) -> String?
    /// What was said, in order. Throws `UnreadableTranscript` when it is there
    /// but in a form this version does not know.
    func transcript(id: String, folder: String, in environment: AgentEnvironment) async throws -> [TranscriptMessage]
    /// Everything with token counts in it, and only for the conversation `id`.
    func usageFiles(in environment: AgentEnvironment) -> [String]
    func usageFiles(id: String, folder: String, in environment: AgentEnvironment) -> [String]
    /// Throws `UncountedUsage` when there are tokens that cannot be counted.
    func usage(in file: String) throws -> [ConversationUsage]
    /// What was added after `start`, an `end` from before.
    func usage(in file: String, from start: Int) throws -> [ConversationUsage]
    func usage(id: String, folder: String, in environment: AgentEnvironment) throws -> [ConversationUsage]
    func usageKey(_ file: String) -> String
    var savesTotals: Bool { get }
    /// - Parameter launcher: what starts the agent, sandbox included.
    func command(launcher: String, flags: String, conversation: Conversation) -> String
}

enum Conversation: Equatable, Sendable {
    case new(id: String?)
    case resume(id: String)
}

extension AgentAdapter {
    var reportedName: String { kind.rawValue }
    var hasServer: Bool { false }
    func conversationId(openFiles: [String]) -> String? { nil }
    func conversationIds(
        folder: String, writtenIn turn: ClosedRange<Date>, insteadOf current: String?, in environment: AgentEnvironment
    ) -> [String] { [] }

    func isValidId(_ id: String) -> Bool { UUID(uuidString: id) != nil }

    /// Joins the parts of a command that are there.
    func line(_ parts: String?...) -> String {
        parts.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

enum Agents {
    static let all: [any AgentAdapter] = [
        ClaudeAdapter(), CodexAdapter(), VibeAdapter(), PiAdapter(), OpenCodeAdapter(),
    ]

    /// Nil for an agent this version does not know.
    static func adapter(for kind: AgentKind) -> (any AgentAdapter)? {
        all.first { $0.kind == kind }
    }
}
