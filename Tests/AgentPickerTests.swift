import SwiftUI
import Testing
@testable import Canopy

/// Choosing which agent a session runs, and what depends on that choice.
@Suite("Choosing an agent") struct AgentPickerTests {
    private func environment(_ installed: [AgentKind], isComplete: Bool = true) -> AgentEnvironment {
        AgentEnvironment(home: "/nowhere", executables: Dictionary(uniqueKeysWithValues: installed.map { ($0, "/bin/\($0.rawValue)") }),
                         isComplete: isComplete)
    }

    private func project(_ agent: AgentKind? = nil, sandbox: SandboxBackend? = nil, flags: [String: String] = [:]) -> Project {
        var project = Project(name: "p", repositoryPath: "/tmp/p")
        project.agent = agent
        project.agentFlags = flags
        project.sandboxChoice = sandbox.map { SandboxChoice($0) }
        return project
    }

    // MARK: - Which agents

    @Test func missingAgentCannotBeChosen() throws {
        let choices = AgentChoice.all(in: environment([.claude, .vibe]))
        #expect(choices.map(\.kind) == AgentKind.all)
        #expect(choices.filter(\.canBeChosen).map(\.kind) == [.claude, .vibe])
        #expect(choices[1].name == "Codex")
        #expect(choices[1].state == .missing(installCommand: CodexAdapter().installCommand))
    }

    /// Not knowing is not the same as not being there.
    @Test func everyAgentCanBeChosenUntilTheShellAnswers() {
        #expect(AgentChoice.all(in: nil).filter { !$0.canBeChosen }.isEmpty)
        #expect(AgentChoice.all(in: environment([], isComplete: false)).filter { !$0.canBeChosen }.isEmpty)
    }

    /// The virtual machine has its own Claude.
    @Test func claudeNeedNotBeInstalledForAVirtualMachine() {
        let choices = AgentChoice.all(in: environment([]), sandbox: .appleContainer)
        #expect(choices.filter(\.canBeChosen).map(\.kind) == [.claude])
        #expect(AgentChoice.all(in: environment([]), sandbox: .claudeNative).filter(\.canBeChosen).isEmpty)
    }

    /// Showing another agent instead would save that one.
    @Test func aSavedAgentThisVersionDoesNotKnowIsShown() throws {
        let other = AgentKind(rawValue: "other")
        let choice = try #require(AgentChoice.all(in: nil, saved: other).last)
        #expect(choice.kind == other)
        #expect(choice.state == .unknown)
        #expect(!choice.canBeChosen)
    }

    /// Greyed out in the menu, and refused if it is chosen some other way.
    @Test @MainActor func thePickerDoesNotTakeAMissingAgent() {
        var chosen: AgentKind? = .claude
        let picker = AgentPicker(
            selection: Binding(get: { chosen }, set: { chosen = $0 }),
            choices: AgentChoice.all(in: environment([.claude, .pi])), inherited: .claude)
        picker.checked.wrappedValue = .codex
        #expect(chosen == .claude)
        picker.checked.wrappedValue = .pi
        #expect(chosen == .pi)
        picker.checked.wrappedValue = nil
        #expect(chosen == nil)
        #expect(picker.choices.map(\.label) == [
            "Claude", "Codex (not installed)", "Vibe (not installed)", "Pi", "OpenCode (not installed)"])
    }

    // MARK: - A new session

    @Test func pickerStartsAtTheProjectsAgent() {
        let settings = CanopySettings()
        #expect(SessionOptions(project: project(), settings: settings).agent == .claude)
        #expect(SessionOptions(project: project(.codex), settings: settings).agent == .codex)
        var codex = settings
        codex.defaultAgent = .pi
        #expect(SessionOptions(project: project(), settings: codex).agent == .pi)
        #expect(SessionOptions(project: nil, settings: codex).agent == .pi)
    }

    @Test func changingAgentDropsTheOtherAgentsFlags() {
        var options = SessionOptions(project: nil, settings: CanopySettings())
        options.flags = "--model fable"
        options.choose(.claude)
        #expect(options.flags == "--model fable", "nothing changed")
        options.choose(.codex)
        #expect(options.flags == "")
        #expect(options.ownFlags == nil, "blank inherits")
        options.flags = " --full-auto "
        #expect(options.ownFlags == "--full-auto")
    }

    @Test func inheritedFlagsAreThoseOfTheAgent() {
        var settings = CanopySettings()
        settings.agentFlags["pi"] = "--verbose"
        let project = project(flags: ["codex": "--search"])
        var options = SessionOptions(project: project, settings: settings)
        #expect(options.inheritedFlags(project: project, settings: settings) == "--permission-mode auto")
        options.choose(.codex)
        #expect(options.inheritedFlags(project: project, settings: settings) == "--search")
        options.choose(.pi)
        #expect(options.inheritedFlags(project: project, settings: settings) == "--verbose")
        options.choose(.vibe)
        #expect(options.inheritedFlags(project: project, settings: settings) == "")
    }

    /// The sandbox is never turned off for the user: they turn it off.
    @Test(arguments: [SandboxBackend.appleContainer, .dockerSbx, .claudeNative])
    func sandboxIsOffForAgentsThatCannotUseIt(sandbox: SandboxBackend) throws {
        let settings = CanopySettings(), all = environment(AgentKind.all)
        let project = project(sandbox: sandbox)
        var options = SessionOptions(project: project, settings: settings)
        func problem() -> String? { options.problem(project: project, settings: settings, environment: all) }
        #expect(problem() == nil)
        // The project's setting is for Claude. Codex has its own.
        options.choose(.codex)
        #expect(problem() == nil)
        options.sandbox = sandbox
        let text = try #require(problem())
        #expect(text.contains("Codex") && text.contains(sandbox.displayName))
        options.sandbox = .off
        #expect(problem() == nil)
        // Chosen for Claude, and still there when the agent changes.
        options.choose(.claude)
        options.sandbox = sandbox
        options.choose(.vibe)
        #expect(options.sandbox == sandbox)
        #expect(problem()?.contains("Vibe") == true)
    }

    @Test func aMissingAgentIsAProblemEvenAsTheDefault() {
        let settings = CanopySettings(), project = project(.codex)
        let options = SessionOptions(project: project, settings: settings)
        #expect(options.problem(project: project, settings: settings, environment: environment([.claude])) == "Codex is not installed.")
        #expect(options.problem(project: project, settings: settings, environment: nil) == nil)
    }

    // MARK: - A project's flags

    @Test func flagsOfEachAgentAreKeptApart() {
        var flags = FlagEdits(own: ["pi": "--old"], inherited: ["claude": "--permission-mode auto"])
        #expect(flags[.claude] == "--permission-mode auto")
        #expect(flags[.codex] == "")
        flags[.codex] = "--search"
        #expect(flags[.claude] == "--permission-mode auto")
        // What is shown is saved, also when it was inherited until now.
        #expect(flags.saved(for: .claude) == ["pi": "--old", "codex": "--search", "claude": "--permission-mode auto"])
        #expect(flags.saved(for: .codex) == ["pi": "--old", "codex": "--search"])
    }

    // MARK: - Finding it again

    @Test @MainActor func paletteFindsSessionsByAgent() async throws {
        try await withAgentHome { home in
            let state = AppState(configDir: home + "/config")
            state.createSession(name: "one", directory: home)
            state.createSession(name: "two", directory: home, agent: .codex)
            let items = CommandPaletteItem.filter(CommandPaletteItem.generate(from: state), query: "codex")
            #expect(items.map(\.title) == ["two"])
            #expect(items.first?.subtitle.hasPrefix("Codex") == true, "says why it was found")
        }
    }

    @Test @MainActor func sessionInfoShowsTheAgentsOwnFlags() async throws {
        try await withAgentHome { home in
            let state = AppState(configDir: home + "/config")
            state.settings.agentFlags["codex"] = "--search"
            state.createSession(name: "one", directory: home)
            state.createSession(name: "two", directory: home, agent: .codex)
            #expect(state.effectiveFlags(for: state.sessions[0]) == "--permission-mode auto")
            #expect(state.effectiveFlags(for: state.sessions[1]) == "--search")
            #expect(state.sessions.map(\.agentName) == ["Claude", "Codex"])
        }
    }
}
