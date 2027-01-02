import SwiftUI

/// Sheet for editing an existing project's configuration.
struct EditProjectSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    let project: Project
    private let globalSettings: CanopySettings

    @State private var projectName: String
    @State private var filesToCopy: String
    @State private var symlinkPaths: String
    @State private var setupCommands: String
    @State private var overridesGlobal: Bool
    @State private var autoStartClaude: Bool
    /// Nil follows the default agent.
    @State private var agent: AgentKind?
    private var effectiveAgent: AgentKind { agent ?? globalSettings.defaultAgent }
    @State private var flags: FlagEdits
    @State private var sandboxChoice: SandboxChoice
    private var sandboxBackend: SandboxBackend {
        get { sandboxChoice.backend ?? .off }
        nonmutating set { sandboxChoice = SandboxChoice(newValue) }
    }
    @State private var otherAgentsSandbox: SandboxChoice
    @State private var sandboxAdditions: SandboxAdditions
    @State private var sbxFlags: String
    @State private var containerImage: String
    @State private var containerFlags: String
    @State private var sandboxStatus: SandboxChecker.Status?
    @State private var checkingSandbox = false
    @State private var selectedColorIndex: Int

    init(project: Project, settings: CanopySettings) {
        self.project = project
        self.globalSettings = settings
        self._projectName = State(initialValue: project.name)
        self._filesToCopy = State(initialValue: project.filesToCopy.joined(separator: ", "))
        self._symlinkPaths = State(initialValue: project.symlinkPaths.joined(separator: ", "))
        self._setupCommands = State(initialValue: project.setupCommands.joined(separator: ", "))
        self._overridesGlobal = State(initialValue:
            project.autoStartClaude != nil || !project.agentFlags.isEmpty
            || project.sandboxChoice != nil || project.sbxFlags != nil
            || project.containerImage != nil || project.containerFlags != nil
            || project.otherAgentsSandbox != nil || !project.sandboxWritable.isEmpty || !project.sandboxHidden.isEmpty
            || project.sandboxAllowsPush)
        // Seed from effective values so enabling the override changes
        // nothing until the user actually changes a field.
        let seeds = ClaudeOverrideDefaults(project: project, settings: settings)
        self._autoStartClaude = State(initialValue: seeds.autoStartClaude)
        self._agent = State(initialValue: project.agent)
        self._flags = State(initialValue: FlagEdits(own: project.agentFlags, inherited: settings.agentFlags))
        self._sandboxChoice = State(initialValue: seeds.sandboxChoice)
        self._otherAgentsSandbox = State(initialValue: seeds.otherAgentsSandbox)
        self._sandboxAdditions = State(initialValue: SandboxAdditions(writable: project.sandboxWritable, hidden: project.sandboxHidden, allowsPush: project.sandboxAllowsPush))
        self._sbxFlags = State(initialValue: seeds.sbxFlags)
        self._containerImage = State(initialValue: project.containerImage ?? "")
        self._containerFlags = State(initialValue: project.containerFlags ?? "")
        self._selectedColorIndex = State(initialValue: project.colorIndex ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Edit Project")
                .font(.title2)
                .fontWeight(.bold)
                .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Repository Path")
                            .font(.subheadline)
                            .fontWeight(.medium)
                        Text(project.repositoryPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Project Name")
                            .font(.subheadline)
                            .fontWeight(.medium)
                        TextField("my-project", text: $projectName)
                            .textFieldStyle(.roundedBorder)
                    }

                    // Project color
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Project Color")
                            .font(.subheadline)
                            .fontWeight(.medium)
                        HStack(spacing: 8) {
                            ForEach(0..<ProjectColor.allColors.count, id: \.self) { index in
                                Circle()
                                    .fill(ProjectColor.allColors[index])
                                    .frame(width: 20, height: 20)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: selectedColorIndex == index ? 2 : 0)
                                            .padding(selectedColorIndex == index ? -2 : 0)
                                    )
                                    .onTapGesture { selectedColorIndex = index }
                            }
                        }
                    }

                    Divider()

                    Text("Worktree Configuration")
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Files to copy")
                            .font(.subheadline)
                        TextField(".env, .env.local", text: $filesToCopy)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Directories to symlink")
                            .font(.subheadline)
                        TextField("node_modules, .venv", text: $symlinkPaths)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Setup commands")
                            .font(.subheadline)
                        TextField("npm install", text: $setupCommands)
                            .textFieldStyle(.roundedBorder)
                    }

                    Divider()

                    Text("Sessions")
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)

                    AgentPicker(
                        selection: $agent,
                        choices: AgentChoice.all(
                            in: appState.agentEnvironment, sandbox: effectiveSandbox, saved: effectiveAgent),
                        inherited: globalSettings.defaultAgent)
                        .font(.subheadline)
                        .task { await appState.loadAgentEnvironment() }

                    Toggle("Override global settings", isOn: $overridesGlobal)
                        .font(.subheadline)

                    if overridesGlobal {
                        Toggle("Start the agent automatically", isOn: $autoStartClaude)
                            .font(.subheadline)
                            .padding(.leading, 16)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(effectiveAgent.displayName) flags")
                                .font(.subheadline)
                            TextField(effectiveAgent == .claude ? "e.g. --model sonnet" : "No flags", text: $flags[effectiveAgent])
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }
                        .padding(.leading, 16)

                        Text("Sandbox")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .padding(.leading, 16)
                        Picker("Claude", selection: Binding(
                            get: { sandboxChoice },
                            set: { choice in
                                guard let newValue = choice.backend else { return }
                                if newValue == .off {
                                    sandboxBackend = .off
                                    sandboxStatus = nil
                                } else {
                                    checkingSandbox = true
                                    Task.detached(priority: .utility) {
                                        let status = await SandboxChecker.check(backend: newValue)
                                        await MainActor.run {
                                            sandboxStatus = status
                                            sandboxBackend = status == .available ? newValue : .off
                                            checkingSandbox = false
                                        }
                                    }
                                }
                            }
                        )) {
                            SandboxBackendUI.choices(saved: sandboxChoice)
                        }
                            .font(.subheadline)
                            .padding(.leading, 16)
                            .disabled(checkingSandbox)
                        // Same caveats as Settings: a security choice should
                        // explain itself wherever it is offered.
                        Text(SandboxBackendUI.description(for: sandboxChoice))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 16)

                        if let status = sandboxStatus, status != .available {
                            Text(SandboxBackendUI.warning(for: status))
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.leading, 16)
                        }

                        if sandboxBackend == .dockerSbx {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Sandbox flags")
                                    .font(.subheadline)
                                TextField("e.g. --memory 8g", text: $sbxFlags)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            .padding(.leading, 16)
                        }

                        if sandboxBackend == .appleContainer {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Container image")
                                    .font(.subheadline)
                                TextField("blank = use global (\(globalSettings.containerImage))", text: $containerImage)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                Text("Container flags")
                                    .font(.subheadline)
                                TextField(containerFlagsPlaceholder, text: $containerFlags)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                Text("Leave blank to inherit the global values.")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.leading, 16)
                        }

                        Group {
                            OtherAgentsSandboxPicker(choice: $otherAgentsSandbox, claudes: sandboxChoice)
                            if sandboxBackend == .canopy || otherAgentsSandbox.backend == .canopy {
                                SandboxAdditionsEditor(folders: $sandboxAdditions, inherited: SandboxAdditions(
                                    writable: globalSettings.sandboxWritable, hidden: globalSettings.sandboxHidden))
                                Toggle("Let agents push and open pull requests", isOn: $sandboxAdditions.allowsPush)
                                Text("The agent can use your SSH agent and your GitHub sign-in, for every repository and server they open, not only this one.")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.subheadline)
                        .padding(.leading, 16)
                    }
                }
            }

            Divider()
                .padding(.vertical, 8)

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(projectName.isEmpty || checkingSandbox)
            }
        }
        .padding(20)
        .frame(width: 480)
        .frame(minHeight: 380, idealHeight: 520)
    }

    private var effectiveSandbox: SandboxBackend {
        (overridesGlobal ? sandboxChoice : globalSettings.sandboxChoice).backend ?? .off
    }

    private func save() {
        var updated = project
        updated.name = projectName
        updated.filesToCopy = parseCSV(filesToCopy)
        updated.symlinkPaths = parseCSV(symlinkPaths)
        updated.setupCommands = parseCSV(setupCommands)
        updated.autoStartClaude = overridesGlobal ? autoStartClaude : nil
        updated.agent = agent
        updated.agentFlags = overridesGlobal ? flags.saved(for: effectiveAgent) : [:]
        updated.sandboxChoice = overridesGlobal ? sandboxChoice : nil
        updated.otherAgentsSandbox = overridesGlobal ? otherAgentsSandbox : nil
        updated.sandboxWritable = overridesGlobal ? sandboxAdditions.writable : []
        updated.sandboxHidden = overridesGlobal ? sandboxAdditions.hidden : []
        updated.sandboxAllowsPush = overridesGlobal && sandboxAdditions.allowsPush
        updated.sbxFlags = overridesGlobal ? sbxFlags : nil
        // Blank image/flags mean "inherit global", so store nil rather than
        // letting an empty string override a configured global value.
        updated.containerImage = overridesGlobal ? nilIfBlank(containerImage) : nil
        updated.containerFlags = overridesGlobal ? nilIfBlank(containerFlags) : nil
        updated.colorIndex = selectedColorIndex
        appState.updateProject(updated)
        dismiss()
    }

    private func parseCSV(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func nilIfBlank(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var containerFlagsPlaceholder: String {
        let global = globalSettings.containerFlags.trimmingCharacters(in: .whitespaces)
        return global.isEmpty ? "blank = use global flags" : "blank = use global (\(global))"
    }
}

/// Shared user-facing strings for sandbox backend validation.
enum SandboxBackendUI {
    static func name(of choice: SandboxChoice) -> String { choice.backend?.displayName ?? "unknown" }

    /// The rows of every picker of Claude's sandbox. A saved sandbox this version
    /// does not know gets its own row: showing it as "Off" would save it as "Off".
    @ViewBuilder static func choices(saved: SandboxChoice) -> some View {
        if let name = saved.unknownName {
            Text("Unknown (\(name))").tag(saved)
        }
        Text(SandboxBackend.off.displayName).tag(SandboxChoice(.off))
        Text(SandboxBackend.canopy.displayName).tag(SandboxChoice(.canopy))
        Text(SandboxBackend.claudeNative.displayName).tag(SandboxChoice(.claudeNative))
        Text("\(SandboxBackend.dockerSbx.displayName) — legacy, no session resume").tag(SandboxChoice(.dockerSbx))
        Text(SandboxBackend.appleContainer.displayName).tag(SandboxChoice(.appleContainer))
    }

    /// The same for all other agents, which can run in none that is made for Claude.
    @ViewBuilder static func choicesForOthers(saved: SandboxChoice) -> some View {
        if !runsOthers(saved) {
            Text("Unknown (\(saved.unknownName ?? saved.backend?.displayName ?? ""))").tag(saved)
        }
        Text(SandboxBackend.off.displayName).tag(SandboxChoice(.off))
        Text(SandboxBackend.canopy.displayName).tag(SandboxChoice(.canopy))
    }

    static func descriptionForOthers(_ choice: SandboxChoice) -> String {
        guard runsOthers(choice) else {
            return "These agents can't run in the saved sandbox. Their sessions won't start until you choose another."
        }
        return choice.backend == .off ? "No isolation. They can read and write anything you can." : description(for: choice)
    }

    private static func runsOthers(_ choice: SandboxChoice) -> Bool { choice.backend.map { $0 == .off || $0 == .canopy } ?? false }

    static func description(for choice: SandboxChoice, agent: AgentKind = .claude) -> String {
        guard let name = choice.unknownName else { return description(for: choice.backend ?? .off, agent: agent) }
        return "This version of Canopy can't run the saved sandbox (\(name)). Sessions that use it won't start until you choose another."
    }

    /// What a backend actually protects. This is a security setting, and the
    /// picker previously said only its name -- "Claude sandbox" gives no hint
    /// that reads are unrestricted, and "Off" none that there is no boundary
    /// at all.
    static func description(for backend: SandboxBackend, agent: AgentKind = .claude) -> String {
        switch backend {
        case .off:
            return "No isolation. \(agent.displayName) can read and write anything you can."
        case .canopy:
            return "Runs the whole agent in a macOS sandbox. It can change this folder, the repository's commits and branches, its own files, package caches and temporary files. It can't read your SSH keys, cloud sign-ins, browser data or Keychain. It can read your other files and use the internet."
        case .claudeNative:
            return "Sandboxes Bash only, via macOS Seatbelt — nothing to install. Writes are limited to an allowlist; reads are only deny-listed, so credentials remain readable. Session resume works."
        case .dockerSbx:
            return "Runs Claude in a Docker microVM, always without permission prompts. Legacy: Canopy does not resume the conversation, which stays inside the VM. Type /resume to pick it up. It can change the repository's git settings and hooks, which run on your Mac when you use git."
        case .appleContainer:
            return "Runs Claude in a lightweight VM. It can change this folder, its repository and your Claude conversations. It can read your Claude and git settings, and nothing else on your Mac. The strongest option, with a worktree: in a repository's main folder it can still change how git works there. Requires macOS 26+ on Apple silicon and a built image."
        }
    }

    static func warning(for status: SandboxChecker.Status) -> String {
        switch status {
        case .missingDocker:
            return "Docker not found. Install Docker Desktop from docker.com."
        case .missingSbx:
            return "sbx not found. Install with: brew install docker/tap/sbx"
        case .missingContainer:
            return "container not found. Requires macOS 26+ on Apple silicon -- install with: brew install container"
        case .containerSystemStopped:
            return "container runtime is not running. Start it with: container system start"
        case .missingKernel:
            return "container runtime has no Linux kernel installed. Run: container system kernel set --recommended"
        case .available:
            return ""
        }
    }

    /// The command to send to a session's terminal at launch, given the sandbox
    /// preflight result. When the backend is ready, run Claude as built;
    /// otherwise echo the actionable warning instead of firing the command and
    /// letting the runtime print a cryptic error (e.g. an XPC connection error
    /// when the container daemon is stopped).
    static func launchCommand(for status: SandboxChecker.Status, command: String) -> String {
        guard status != .available else { return command }
        return "echo " + SandboxBackend.shellSingleQuoted("⚠️  Canopy: " + warning(for: status))
    }
}
