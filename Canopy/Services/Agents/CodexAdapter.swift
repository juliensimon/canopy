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

    /// After `/new` it holds both files open, and the newest is current. Names
    /// start with the time, so they sort by it.
    func conversationId(openFiles: [String]) -> String? {
        openFiles
            .filter { ($0 as NSString).lastPathComponent.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }
            .sorted { ($0 as NSString).lastPathComponent > ($1 as NSString).lastPathComponent }
            .first { !Self.isHelper($0) }
            .map { String($0.dropLast(".jsonl".count).suffix(36)) }
            .flatMap { isValidId($0) ? $0 : nil }
    }

    /// `/review` and the helpers Codex starts have conversations of their own.
    static func isHelper(_ rollout: String) -> Bool {
        struct Line: Decodable {
            struct Payload: Decodable { let thread_source: String? }
            let payload: Payload?
        }
        guard let first = JSONLines.first(of: rollout),
              let source = (try? JSONDecoder().decode(Line.self, from: first))?.payload?.thread_source else { return false }
        return source != "user"
    }

    /// Without `--no-daemon`, one server in the background does the work of every
    /// Codex window. It has all their conversations open, goes on after the tab
    /// is closed, and would be outside a tab's sandbox.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        let hasChoice = flags.split(whereSeparator: \.isWhitespace).contains {
            $0 == "--no-daemon" || $0 == "--remote" || $0.hasPrefix("--remote=")
        }
        let server = hasChoice ? nil : "--no-daemon"
        return switch conversation {
        case .new: line(launcher, server, flags)
        case .resume(let id): line(launcher, "resume \(id)", server, flags)
        }
    }

    func ownFiles(in environment: AgentEnvironment) -> AgentFiles {
        let folder = environment.folder(.codex)
        return AgentFiles(
            state: [folder],
            protected: [
                "config.toml", "managed_config.toml", ".env", "hooks.json", "hooks", "prompts", "skills", "plugins", ".tmp",
                "rules", "agents", "AGENTS.md", "AGENTS.override.md", "environments.toml", "themes", "automations", "memories",
                // Comes with the instructions for each model.
                "models_cache.json",
                // Codex itself, and what every open session finds its programs with.
                "packages", "app-server-daemon", "app-server-control", "shell_snapshots", "tmp",
            ].map(folder.appendingPath),
            worktrees: [folder.appendingPath("worktrees")],
            data: ["sessions", "archived_sessions", "log"],
            credentials: ["auth.json", ".credentials.json"].map(folder.appendingPath))
    }

    /// Its own sandbox cannot start inside another, and then every command
    /// fails. And it asks whether to trust a new folder, saves the answer in
    /// its settings, and cannot go on when it may not change them. Only this
    /// form of the setting answers it.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        let own = flag(["--sandbox", "-s", "--full-auto"], in: flags) ?? (flags.contains("sandbox_mode") ? "sandbox_mode" : nil)
        if let own {
            return .refuse("Codex can't use its own sandbox inside Canopy's. Remove \(own) from this session's Codex flags, or turn Canopy's sandbox off for it.")
        }
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let trust = folders.map { #"\#(quoted($0))={trust_level="trusted"}"# }.joined(separator: ",")
        return .run(
            flags: line(
                "-c " + SandboxBackend.shellSingleQuoted(#"sandbox_mode="danger-full-access""#),
                "-c " + SandboxBackend.shellSingleQuoted("projects={\(trust)}"), flags),
            environment: [:])
    }
}
