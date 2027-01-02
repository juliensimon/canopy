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

    /// Its own files, for the sandbox. Take the names from what its program
    /// reads, not from what it writes while you watch.
    func ownFiles(in environment: AgentEnvironment) -> AgentFiles
    /// A folder where it keeps something for every project that it later obeys,
    /// and which parts of it are this session's.
    func perProject(folder: String, repository: String?, in environment: AgentEnvironment) -> SandboxProfile.PerProject?
    /// What it needs to run inside Canopy's sandbox.
    /// - Parameter folders: those it works in, which it need not ask about.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement
}

struct AgentFiles: Sendable {
    /// Where it keeps conversations, logs and the like.
    var state: [String]
    var statePrefixes: [String] = []
    /// In there, programs, what makes it run programs, and what changes what it
    /// may do. Another session, perhaps without a sandbox, would obey it.
    var protected: [String]
    /// Folders where it puts copies of programs by the hash of what is in them,
    /// and later runs those that are there. New ones have to come.
    var addOnly: [String] = []
    /// Folders where it makes worktrees of the person's repositories.
    var worktrees: [String] = []
    /// Names in there of what never holds a program, whatever the settings say.
    var data: Set<String> = []
    /// Its sign-in, which the other agents must not read.
    var credentials: [String]
    /// Addresses and passwords of its servers. One outside the sandbox does what
    /// anyone who has them asks for, so no agent inside may read them.
    var servers: [String] = []
    /// Folders among those two that it will not start without, and a file
    /// with what it would write in there itself.
    var needed: [String] = []
    var neededFile: (path: String, text: String)?
}

enum Confinement: Equatable, Sendable {
    /// - Parameter flags: the person's, with what the agent needs in front.
    case run(flags: String, environment: [String: String])
    /// Why not, in words for the user.
    case refuse(String)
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

    func perProject(folder: String, repository: String?, in environment: AgentEnvironment) -> SandboxProfile.PerProject? { nil }

    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        .run(flags: flags, environment: [:])
    }

    /// A sign-in that can also name a command to run. It is written only to
    /// renew it, which one with a plain key never needs.
    func unlessRenewed(_ signIn: String) -> [String] {
        let text = (try? String(contentsOfFile: signIn, encoding: .utf8)) ?? ""
        return text.contains("\"oauth\"") ? [] : [signIn]
    }

    /// The first of these in the flags, `--name value` or `--name=value`, also
    /// with quotes, which the shell takes away.
    func flag(_ names: [String], in flags: String) -> String? {
        flags.filter { !#""'\"#.contains($0) }.split(whereSeparator: \.isWhitespace).lazy.compactMap { word in
            names.first { word == $0 || word.hasPrefix($0 + "=") }
        }.first
    }

    /// Joins the parts of a command that are there.
    func line(_ parts: String?...) -> String {
        parts.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension String {
    /// A path inside this folder.
    func appendingPath(_ name: String) -> String { (self as NSString).appendingPathComponent(name) }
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
