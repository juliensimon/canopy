import Foundation
import Testing
@testable import Canopy

/// Which sandbox a tab gets, and the folders the person adds to it.
@Suite("Sandbox choice")
@MainActor
struct SandboxChoiceTests {
    private let fm = FileManager.default
    private nonisolated static let others = AgentKind.all.filter { $0 != .claude }

    /// A made-up home with a folder to work in and every agent installed.
    private func withState(_ body: (AppState, SandboxGround) async throws -> Void) async throws {
        let ground = try SandboxGround()
        let state = AppState(configDir: ground.home + "/.config/canopy")
        state.agentEnvironment = AgentEnvironment(
            home: ground.home, executables: Dictionary(uniqueKeysWithValues: AgentKind.all.map { ($0, "/usr/bin/true") }))
        defer { state.stopAllSessions() }
        try await body(state, ground)
    }

    private func decode<T: Decodable>(_ json: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(json.utf8)) }

    private func copy<T: Codable>(_ value: T) throws -> T { try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) }

    private func session(_ kind: AgentKind, in folder: String, project: Project? = nil) -> SessionInfo {
        var session = SessionInfo(name: "t", workingDirectory: folder, projectId: project?.id)
        session.agent = kind
        return session
    }

    private func command(_ plan: LaunchPlan) -> String? {
        if case .run(let command, _) = plan { return command }
        return nil
    }

    private func reason(_ plan: LaunchPlan) -> String {
        if case .refuse(let reason) = plan { return reason }
        return ""
    }

    // MARK: - Which sandbox

    /// Also with settings that 1.2.1 wrote, which know only Claude.
    @Test(arguments: others) func otherAgentsAreSandboxedByDefault(kind: AgentKind) async throws {
        try await withState { state, ground in
            for settings in [CanopySettings(), try decode("{}"), try decode(#"{"sandboxBackend":"off"}"#), try decode(#"{"useSandbox":false}"#)] {
                state.settings = settings
                #expect(state.sandboxChoice(for: session(kind, in: ground.work)) == SandboxChoice(.canopy))
                #expect(command(state.launchPlan(for: session(kind, in: ground.work)))?.hasPrefix("/usr/bin/sandbox-exec ") == true)
            }
            // What was chosen for Claude in a project says nothing about others.
            let project: Project = try decode(#"{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/p","sandboxBackend":"off"}"#)
            state.projects = [project]
            #expect(state.sandboxChoice(for: session(kind, in: ground.work, project: project)) == SandboxChoice(.canopy))
        }
    }

    @Test(arguments: [SandboxBackend.off, .canopy, .claudeNative, .dockerSbx, .appleContainer])
    func claudeKeepsItsSetting(backend: SandboxBackend) async throws {
        try await withState { state, ground in
            #expect(CanopySettings().sandboxChoice == SandboxChoice(.off))
            state.settings = try decode(#"{"sandboxBackend":"\#(backend.rawValue)"}"#)
            #expect(state.sandboxBackend(for: session(.claude, in: ground.work)) == backend)
            state.settings = try decode("{}")
            let project: Project = try decode(
                #"{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/p","sandboxBackend":"\#(backend.rawValue)","otherAgentsSandbox":"off"}"#)
            state.projects = [project]
            #expect(state.sandboxBackend(for: session(.claude, in: ground.work, project: project)) == backend)
            #expect(state.sandboxBackend(for: session(.pi, in: ground.work, project: project)) == .off)
            // Where a new session is offered, it has to say the same.
            for kind in AgentKind.all {
                var options = SessionOptions(project: project, settings: state.settings)
                options.choose(kind)
                #expect(options.effectiveSandbox(project: project, settings: state.settings)
                    == state.sandboxBackend(for: session(kind, in: ground.work, project: project)))
            }
        }
    }

    @Test(arguments: AgentKind.all) func aTabsOwnChoiceWins(kind: AgentKind) async throws {
        try await withState { state, ground in
            var project = Project(name: "p", repositoryPath: "/p", sandboxBackend: .canopy)
            project.otherAgentsSandbox = SandboxChoice(.canopy)
            state.projects = [project]
            var session = session(kind, in: ground.work, project: project)
            session.sandboxBackend = .off
            #expect(state.sandboxBackend(for: session) == .off)
            #expect(command(state.launchPlan(for: session))?.contains("sandbox-exec") == false)
        }
    }

    /// Nothing starts then, above all not without a sandbox.
    @Test(arguments: [#""firecracker""#, "5", "null", "[]"]) func unreadableMeansUnknown(value: String) async throws {
        try await withState { state, ground in
            state.settings = try decode(#"{"otherAgentsSandbox":\#(value)}"#)
            let tab = session(.codex, in: ground.work)
            if value == "null" {
                #expect(state.sandboxBackend(for: tab) == .canopy)
            } else {
                #expect(reason(state.launchPlan(for: tab)).contains("can't run the saved sandbox"))
                #expect(try copy(state.settings).otherAgentsSandbox == state.settings.otherAgentsSandbox)
                #expect(state.settings.lostPieces == (value.contains("fire") ? 0 : 1))
            }
            #expect(command(state.launchPlan(for: session(.claude, in: ground.work))) != nil)

            state.settings = CanopySettings()
            let project: Project = try decode(
                #"{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/p","otherAgentsSandbox":\#(value)}"#)
            state.projects = [project]
            #expect(reason(state.launchPlan(for: session(.codex, in: ground.work, project: project))).isEmpty == (value == "null"))
        }
    }

    /// What is gone may have said that a folder is hidden, or that there is no
    /// sandbox at all. Only the person knows.
    @Test func lostSettingsStartNothingInTheSandbox() async throws {
        try await withState { state, ground in
            let codex = session(.codex, in: ground.work), claude = session(.claude, in: ground.work)
            state.settings = .afterLosingEverything
            #expect(command(state.launchPlan(for: codex)) == nil)
            state.settings = try decode(#"{"sandboxHidden":"/x","sandboxBackend":"off"}"#)
            #expect(command(state.launchPlan(for: codex)) == nil)
            #expect(command(state.launchPlan(for: claude)) != nil)
            state.settings = try decode(#"{"sandboxHidden":[1],"sandboxBackend":"canopy"}"#)
            #expect(command(state.launchPlan(for: claude)) == nil)
            // Less allowed than before needs no question.
            state.settings = try decode(#"{"sandboxWritable":7}"#)
            #expect(command(state.launchPlan(for: codex)) != nil)
            #expect(state.settings.lostPieces == 1)

            var old = CanopySettings()
            #expect(old.asBackup.otherAgentsSandbox == SandboxChoice(.canopy))
            old.otherAgentsSandbox = SandboxChoice(.off)
            #expect(old.asBackup.otherAgentsSandbox == .unreadable)

            // A project that cannot be read may have hidden something.
            state.settings = CanopySettings()
            var orphan = SessionInfo(name: "t", workingDirectory: ground.work, projectId: UUID())
            orphan.agent = .codex
            orphan.sandboxBackend = .canopy
            #expect(command(state.launchPlan(for: orphan)) == nil)
        }
    }

    /// Where a choice is shown, an unknown one must not look like "Off".
    @Test func anUnknownChoiceIsNotShownAsOff() throws {
        let unknown: SandboxChoice = try decode(#""firecracker""#)
        #expect(SandboxBackendUI.name(of: unknown) == "unknown")
        #expect(SandboxBackendUI.name(of: SandboxChoice(.canopy)) == "Canopy sandbox")
        #expect(SandboxBackendUI.description(for: unknown, agent: .codex).contains("firecracker"))
        for choice in [unknown, SandboxChoice(.appleContainer)] {
            #expect(SandboxBackendUI.descriptionForOthers(choice).contains("won't start"))
        }
        #expect(SandboxBackendUI.descriptionForOthers(SandboxChoice(.off)).contains("No isolation"))
    }

    @Test func settingsSurviveARoundTrip() throws {
        var settings = CanopySettings()
        settings.otherAgentsSandbox = SandboxChoice(.off)
        settings.sandboxWritable = ["/a b", #"/it's "c""#]
        settings.sandboxHidden = ["/é"]
        let read = try copy(settings)
        #expect(read.otherAgentsSandbox == settings.otherAgentsSandbox)
        #expect(read.sandboxWritable == settings.sandboxWritable)
        #expect(read.sandboxHidden == settings.sandboxHidden)
        #expect(read.sandboxChoice == settings.sandboxChoice)

        var project = Project(name: "p", repositoryPath: "/p")
        #expect(try copy(project).otherAgentsSandbox == nil)
        #expect(try copy(project).sandboxWritable.isEmpty)
        project.otherAgentsSandbox = SandboxChoice(.off)
        project.sandboxWritable = ["/w"]
        project.sandboxHidden = ["/h"]
        let readProject = try copy(project)
        #expect(readProject.otherAgentsSandbox == SandboxChoice(.off))
        #expect(readProject.sandboxWritable == ["/w"])
        #expect(readProject.sandboxHidden == ["/h"])
    }

    // MARK: - Folders of the person's

    /// Tried for real, with the command that a tab runs.
    @Test func projectFoldersAddToGlobalOnes() async throws {
        try await withState { state, ground in
            for folder in ["everywhere", "here", "elsewhere", "private"] { try ground.write("a secret", to: folder + "/f") }
            try ground.write("a secret", to: "work/.env")
            try ground.write("""
                #!/bin/sh
                cd "$HOME"; for f in everywhere here elsewhere private; do echo a > $f/new && echo "changed-$f"; done
                for f in everywhere here elsewhere private work/.env; do cat $f/f $f 2>/dev/null | grep -q secret && echo "read-$f"; done
                """, to: "bin/codex")
            chmod(ground.home + "/bin/codex", 0o755)
            state.settings.sandboxWritable = [ground.home + "/everywhere"]
            state.settings.sandboxHidden = [ground.home + "/private"]
            var project = Project(name: "p", repositoryPath: ground.home + "/p")
            project.sandboxWritable = [ground.home + "/here", ground.home + "/not-there"]
            project.sandboxHidden = [ground.work + "/.env"]
            state.projects = [project]

            @MainActor func run(_ session: SessionInfo) async throws -> Set<String> {
                #expect(await state.prepareSandbox(for: session) == nil)
                let start = try #require(command(state.launchPlan(for: session)))
                let result = try await ground.run("cd \"$F\" && " + start, variables: [
                    "F": ground.work, "PATH": ground.home + "/bin:/usr/bin:/bin",
                ])
                return Set(result.output.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("changed-") || $0.hasPrefix("read-") })
            }
            #expect(try await run(session(.codex, in: ground.work, project: project))
                == ["changed-everywhere", "changed-here", "read-everywhere", "read-here", "read-elsewhere"])
            #expect(try await run(session(.codex, in: ground.work))
                == ["changed-everywhere", "read-everywhere", "read-here", "read-elsewhere", "read-work/.env"])
        }
    }

    @Test func dangerousFoldersAreRefused() async throws {
        try await withState { state, ground in
            let home = ground.home
            for folder in ["src/app", "tools", ".ssh/keys", ".claude/hooks", ".config/other", "safe"] {
                try fm.createDirectory(atPath: home + "/" + folder, withIntermediateDirectories: true)
            }
            try ground.write("", to: "tools/codex")
            try fm.createSymbolicLink(atPath: home + "/link", withDestinationPath: home + "/src")
            state.agentEnvironment?.executables[.codex] = home + "/tools/codex"
            let refused = [
                "/", "/Users", home, home + "/", home + "/src/..", (home as NSString).deletingLastPathComponent,
                // Around or inside something that is protected or hidden.
                home + "/.ssh", home + "/.ssh/keys", home + "/.config", home + "/.config/canopy", home + "/.claude", home + "/.claude/hooks",
                // An agent could replace the program that runs outside.
                home + "/tools",
                home + "/link", home + "/missing", home + "/tools/codex", "src", "",
            ]
            for folder in refused {
                let problem = SandboxRules.problem(withWritable: folder, configDir: state.configDir, in: state.knownEnvironment)
                #expect(problem != nil, "\(folder)")
                // Typed into the file by hand, or true only since yesterday.
                state.settings.sandboxWritable = [folder]
                let isThere = fm.fileExists(atPath: folder)
                #expect((command(state.launchPlan(for: session(.pi, in: ground.work))) == nil) == isThere, "\(folder)")
            }
            for folder in [home + "/src", home + "/src/app", home + "/.config/other", home + "/safe"] {
                #expect(SandboxRules.problem(withWritable: folder, configDir: state.configDir, in: state.knownEnvironment) == nil, "\(folder)")
                state.settings.sandboxWritable = [folder]
                #expect(command(state.launchPlan(for: session(.pi, in: ground.work))) != nil, "\(folder)")
            }
            #expect(SandboxRules.problem(withWritable: home + "/.ssh", configDir: state.configDir, in: state.knownEnvironment)?.contains(".ssh") == true)
        }
    }

    /// What the sheets do with what was picked in the panel.
    @Test func addingFolders() async throws {
        try await withState { state, ground in
            let home = ground.home
            try fm.createDirectory(atPath: home + "/src", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home + "/link", withDestinationPath: home + "/src")
            let (paths, refusal) = SandboxAdditions.adding([home + "/link", home, home + "/src", home + "/.ssh"], to: ["/old"]) {
                SandboxRules.problem(withWritable: $0, configDir: state.configDir, in: state.knownEnvironment)
            }
            #expect(paths == ["/old", home + "/src"])
            #expect(refusal?.contains("home folder") == true)
        }
    }

    /// Its own folder or program hidden, an agent fails in strange ways.
    @Test func whatTheAgentNeedsCannotBeHidden() async throws {
        try await withState { state, ground in
            let home = ground.home
            try ground.write("{}", to: ".codex/config.toml")
            for (path, isFine) in [
                (home, false), ("/", false), (ground.work, false), (home + "/.codex", false), ("/usr/bin", false),
                (home + "/Documents", true), (ground.work + "/.env", true), (home + "/not-yet", true), (home + "/.pi", true),
            ] {
                state.settings.sandboxHidden = [path]
                #expect((command(state.launchPlan(for: session(.codex, in: ground.work))) != nil) == isFine, "\(path)")
            }
            #expect(SandboxRules.problem(withHidden: home, in: state.knownEnvironment) != nil)
            #expect(SandboxRules.problem(withHidden: "/Users", in: state.knownEnvironment) != nil)
            #expect(SandboxRules.problem(withHidden: home + "/Documents", in: state.knownEnvironment) == nil)
        }
    }
}
