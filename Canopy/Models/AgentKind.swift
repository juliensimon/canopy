import Foundation

/// The agent a session runs. A name this version does not know is kept, and such
/// a session says so instead of starting: it must never run as another agent.
struct AgentKind: RawRepresentable, Codable, Hashable, Sendable {
    let rawValue: String

    static let claude = AgentKind(rawValue: "claude")
    static let codex = AgentKind(rawValue: "codex")
    static let vibe = AgentKind(rawValue: "vibe")
    static let pi = AgentKind(rawValue: "pi")
    static let opencode = AgentKind(rawValue: "opencode")

    /// In the order they are offered.
    static let all: [AgentKind] = [.claude, .codex, .vibe, .pi, .opencode]

    var isKnown: Bool { Self.all.contains(self) }
}
