import Foundation

struct PiAdapter: AgentAdapter {
    let kind = AgentKind.pi
    let displayName = "Pi"
    let executable = "pi"
    let installCommand = "brew install pi-coding-agent"

    func newConversationId(for session: UUID) -> String? { session.uuidString.lowercased() }

    func conversationExists(_ id: String, folder: String, in environment: AgentEnvironment) -> Bool? { nil }

    /// Pi neither keeps its file open nor names it. But it writes to it in each
    /// turn. So when this tab had a turn and its conversation did not grow, it
    /// is on another: a new one, a fork, or one it went back to.
    func conversationIds(
        folder: String, writtenIn turn: ClosedRange<Date>, insteadOf current: String?, in environment: AgentEnvironment
    ) -> [String] {
        let folder = SandboxBackend.realResolvedPath(folder)
        struct Header: Decodable { let id: String; let cwd: String }
        var found: [String] = []
        for file in Self.conversations(in: folder, environment) {
            guard let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            // A report can be read a moment after what was written with it, and
            // the last line can come just after the last report.
            if let current, file.lastPathComponent.hasSuffix("_\(current).jsonl") {
                if written >= turn.lowerBound.addingTimeInterval(-1) { return [] }
                continue
            }
            guard written >= turn.lowerBound, written <= turn.upperBound.addingTimeInterval(1),
                  let first = JSONLines.first(of: file.path),
                  let header = try? JSONDecoder().decode(Header.self, from: first),
                  // Two folders can share a name: `/a/b-c` and `/a-b/c`.
                  SandboxBackend.realResolvedPath(header.cwd) == folder else { continue }
            found.append(header.id)
        }
        return found
    }

    /// `sessions/--<folder>--/<time>_<id>.jsonl`
    static func conversations(in folder: String, _ environment: AgentEnvironment) -> [URL] {
        let name = folder.drop { $0 == "/" }.map { "/\\:".contains($0) ? "-" : String($0) }.joined()
        let sessions = URL(fileURLWithPath: environment.folder(.pi)).appendingPathComponent("sessions/--\(name)--")
        return ((try? FileManager.default.contentsOfDirectory(
            at: sessions, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "jsonl" }
    }

    /// The same flag opens a conversation and creates it.
    func command(launcher: String, flags: String, conversation: Conversation) -> String {
        switch conversation {
        case .new(let id): line(launcher, flags, id.map { "--session-id \($0)" })
        case .resume(let id): line(launcher, flags, "--session-id \(id)")
        }
    }

    func ownFiles(in environment: AgentEnvironment) -> AgentFiles {
        let folder = environment.folder(.pi), signIn = folder.appendingPath("auth.json")
        return AgentFiles(
            state: [folder],
            protected: [
                "settings.json", "models.json", "extensions", "skills", "prompts", "themes", "npm", "git", "bin",
                "AGENTS.md", "SYSTEM.md", "APPEND_SYSTEM.md", "trust.json", "mcp.json", "tools", "keybindings.json",
                // A model in there comes with the address that gets the key.
                "models-store.json",
            ].map(folder.appendingPath) + unlessRenewed(signIn),
            data: ["sessions"], credentials: [signIn] + ["mcp-auth.json", "oauth.json"].map(folder.appendingPath), neededFile: (signIn, "{}"))
    }

    /// It asks whether to trust a new folder and saves the answer where the
    /// sandbox does not let it.
    func confinement(flags: String, folders: [String], temporary: String, in environment: AgentEnvironment) -> Confinement {
        let isAnswered = flag(["--approve", "-a", "--no-approve", "-na"], in: flags) != nil
        return .run(flags: isAnswered ? flags : line("--approve", flags), environment: [:])
    }
}
