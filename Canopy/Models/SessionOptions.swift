import Foundation

/// An agent as it is offered.
struct AgentChoice: Identifiable, Equatable {
    enum State: Equatable {
        case ready
        case missing(installCommand: String)
        /// Saved by another version of Canopy.
        case unknown
    }

    let kind: AgentKind
    let name: String
    let state: State

    var id: AgentKind { kind }
    var canBeChosen: Bool { state == .ready }

    var label: String {
        switch state {
        case .ready: name
        case .missing: "\(name) (not installed)"
        case .unknown: "\(name) (unknown)"
        }
    }

    /// - Parameters:
    ///   - environment: nil, or incomplete, until the shell has answered. Then
    ///     nothing is known to be missing.
    ///   - sandbox: a virtual machine brings its own agent.
    ///   - saved: shown even when this version does not know it.
    static func all(
        in environment: AgentEnvironment?, sandbox: SandboxBackend = .off, saved: AgentKind? = nil
    ) -> [AgentChoice] {
        let known = Agents.all.map { agent in
            let isMissing = environment.map { $0.isComplete && !$0.isInstalled(agent.kind) } ?? false
            let isInside = sandbox.usesVM && sandbox.supports(agent.kind)
            return AgentChoice(
                kind: agent.kind, name: agent.displayName,
                state: isMissing && !isInside ? .missing(installCommand: agent.installCommand) : .ready)
        }
        guard let saved, !saved.isKnown else { return known }
        return known + [AgentChoice(kind: saved, name: saved.displayName, state: .unknown)]
    }
}

extension AgentKind {
    /// As shown to the user.
    var displayName: String { Agents.adapter(for: self)?.displayName ?? rawValue }
}

extension SandboxBackend {
    /// The others are made for Claude.
    func supports(_ agent: AgentKind) -> Bool { self == .off || self == .canopy || agent == .claude }
}

/// The choices for a new session that depend on each other.
struct SessionOptions: Equatable {
    private(set) var agent: AgentKind
    /// As typed. Blank inherits.
    var flags = ""
    /// Nil inherits.
    var sandbox: SandboxBackend?

    init(project: Project?, settings: CanopySettings) {
        agent = project?.agent ?? settings.defaultAgent
    }

    /// Flags are another agent's language. The sandbox stays as it was chosen,
    /// also when the new agent cannot use it: turning it off is for the user.
    mutating func choose(_ agent: AgentKind) {
        guard agent != self.agent else { return }
        self.agent = agent
        flags = ""
    }

    var ownFlags: String? {
        let flags = flags.trimmingCharacters(in: .whitespaces)
        return flags.isEmpty ? nil : flags
    }

    func inheritedFlags(project: Project?, settings: CanopySettings) -> String {
        (project?.agentFlags[agent.rawValue] ?? settings.agentFlags[agent.rawValue] ?? "").trimmingCharacters(in: .whitespaces)
    }

    func effectiveSandbox(project: Project?, settings: CanopySettings) -> SandboxBackend {
        sandbox ?? (project?.sandboxChoice ?? settings.sandboxChoice).backend ?? .off
    }

    /// Why a session with these choices would not start.
    func problem(project: Project?, settings: CanopySettings, environment: AgentEnvironment?) -> String? {
        let backend = effectiveSandbox(project: project, settings: settings)
        guard backend.supports(agent) else {
            return "\(agent.displayName) can't run in this sandbox yet (\(backend.displayName)). Choose Off to run it without one, or choose Claude."
        }
        switch AgentChoice.all(in: environment, sandbox: backend, saved: agent).first(where: { $0.kind == agent })?.state {
        case .missing: return "\(agent.displayName) is not installed."
        case .unknown: return "This version of Canopy doesn't know the agent “\(agent.rawValue)”."
        case .ready, nil: return nil
        }
    }
}

/// The flags of every agent as edited in one place, over those of a wider one.
struct FlagEdits: Equatable {
    var own: [String: String]
    var inherited: [String: String] = [:]

    subscript(agent: AgentKind) -> String {
        get { own[agent.rawValue] ?? inherited[agent.rawValue] ?? "" }
        set { own[agent.rawValue] = newValue }
    }

    /// With what is shown for `agent`, so that a later change of the wider
    /// setting does not change it.
    func saved(for agent: AgentKind) -> [String: String] {
        own.merging([agent.rawValue: self[agent]]) { $1 }
    }
}
