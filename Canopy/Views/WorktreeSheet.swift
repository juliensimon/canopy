import SwiftUI

/// Sheet for creating a new worktree-backed session.
/// The user picks a project, names a branch, and chooses a base branch.
/// Canopy then creates the worktree, copies configs, and opens a session.
struct WorktreeSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss

    /// If set, the project picker is hidden and this project is used.
    let preselectedProjectId: UUID?

    @State private var selectedProjectId: UUID?
    @State private var branchName = ""
    @State private var baseBranch = ""
    @State private var branches: [BranchInfo] = []
    /// Nil until there is a project, whose agent it starts with.
    @State private var options: SessionOptions?
    @State private var sandboxStatus: SandboxChecker.Status?
    @State private var checkingSandbox = false
    @State private var errorMessage: String?
    @State private var isCreating = false

    private var git: GitService { appState.git }

    init(preselectedProjectId: UUID? = nil) {
        self.preselectedProjectId = preselectedProjectId
    }

    var selectedProject: Project? {
        appState.projects.first { $0.id == selectedProjectId }
    }

    private var chosen: Binding<SessionOptions> {
        Binding(
            get: { options ?? SessionOptions(project: selectedProject, settings: appState.settings) },
            set: { options = $0 })
    }

    private var agent: AgentKind { chosen.wrappedValue.agent }

    private var inheritedSandbox: SandboxChoice {
        appState.settings.sandboxChoice(for: agent, in: selectedProject)
    }
    private var sandbox: SandboxBackend {
        chosen.wrappedValue.effectiveSandbox(project: selectedProject, settings: appState.settings)
    }

    private var problem: String? {
        chosen.wrappedValue.problem(
            project: selectedProject, settings: appState.settings, environment: appState.agentEnvironment)
    }

    /// Shows the value this session would inherit, so an empty field is
    /// obviously "same as the project" rather than "no flags".
    private var flagsPlaceholder: String {
        let inherited = chosen.wrappedValue.inheritedFlags(project: selectedProject, settings: appState.settings)
        return inherited.isEmpty ? "No flags inherited" : "\(inherited) (inherited)"
    }

    private var isProjectLocked: Bool { preselectedProjectId != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Worktree Session")
                .font(.title2)
                .fontWeight(.bold)

            if appState.projects.isEmpty {
                noProjectsView
            } else {
                formView
            }
        }
        .padding(20)
        .frame(width: 450)
        .frame(minHeight: 460)
        .task { await appState.loadAgentEnvironment() }
        .onAppear {
            if let preId = preselectedProjectId {
                selectedProjectId = preId
                loadBranches()
            }
        }
    }

    private var noProjectsView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
            Text("No projects configured")
                .font(.headline)
            Text("Add a project first to create worktree sessions.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            }
        }
    }

    private var formView: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Project picker (hidden when preselected)
            if !isProjectLocked {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Project")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Picker("", selection: $selectedProjectId) {
                        Text("Select a project...").tag(nil as UUID?)
                        ForEach(appState.projects) { project in
                            Text(project.name).tag(project.id as UUID?)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedProjectId) { _, _ in
                        options = nil
                        loadBranches()
                    }
                }
            } else if let project = selectedProject {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.orange)
                    Text(project.name)
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
            }

            // Base branch
            VStack(alignment: .leading, spacing: 4) {
                Text("Base Branch")
                    .font(.subheadline)
                    .fontWeight(.medium)
                if branches.isEmpty {
                    TextField("main", text: $baseBranch)
                        .textFieldStyle(.roundedBorder)
                } else {
                    Picker("", selection: $baseBranch) {
                        ForEach(branches) { branch in
                            Text(branch.name).tag(branch.name)
                        }
                    }
                    .labelsHidden()
                }
            }

            // New branch name
            VStack(alignment: .leading, spacing: 4) {
                Text("New Branch Name")
                    .font(.subheadline)
                    .fontWeight(.medium)
                TextField("feat/my-feature", text: $branchName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Agent")
                    .font(.subheadline)
                    .fontWeight(.medium)
                AgentPicker(
                    selection: Binding(get: { agent }, set: { if let new = $0 { chosen.wrappedValue.choose(new) } }),
                    choices: AgentChoice.all(in: appState.agentEnvironment, sandbox: sandbox, saved: agent))
                    .labelsHidden()
                if let problem, sandbox.supports(agent) {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                    InstallHint(agent: agent)
                }
            }

            // Per-session sandbox override
            VStack(alignment: .leading, spacing: 4) {
                Text("Sandbox")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Picker("", selection: Binding(
                    get: { chosen.wrappedValue.sandbox },
                    set: { newValue in
                        guard let backend = newValue, backend != .off else {
                            chosen.wrappedValue.sandbox = newValue
                            sandboxStatus = nil
                            return
                        }
                        checkingSandbox = true
                        Task.detached(priority: .utility) {
                            let status = await SandboxChecker.check(backend: backend)
                            await MainActor.run {
                                sandboxStatus = status
                                chosen.wrappedValue.sandbox = status == .available ? backend : nil
                                checkingSandbox = false
                            }
                        }
                    }
                )) {
                    Text("Use project default (\(SandboxBackendUI.name(of: inheritedSandbox)))").tag(SandboxBackend?.none)
                    Text(SandboxBackend.off.displayName).tag(SandboxBackend?.some(.off))
                    Text(SandboxBackend.canopy.displayName).tag(SandboxBackend?.some(.canopy))
                    Group {
                        Text(SandboxBackend.claudeNative.displayName).tag(SandboxBackend?.some(.claudeNative))
                        Text("\(SandboxBackend.dockerSbx.displayName) — legacy, no session resume").tag(SandboxBackend?.some(.dockerSbx))
                        Text(SandboxBackend.appleContainer.displayName).tag(SandboxBackend?.some(.appleContainer))
                    }
                    .selectionDisabled(agent != .claude)
                }
                .labelsHidden()
                .disabled(checkingSandbox)
                // The caveats belong where the choice is made, not only in
                // Settings -- this picker is the per-session one.
                if problem == nil {
                    Text(SandboxBackendUI.description(for: chosen.wrappedValue.sandbox.map { SandboxChoice($0) } ?? inheritedSandbox, agent: agent))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem, !sandbox.supports(agent) {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let status = sandboxStatus, status != .available {
                    Text(SandboxBackendUI.warning(for: status))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            // Per-session flags override
            VStack(alignment: .leading, spacing: 4) {
                Text("\(agent.displayName) flags")
                    .font(.subheadline)
                    .fontWeight(.medium)
                TextField(flagsPlaceholder, text: chosen.flags)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Text(agent == .claude
                    ? "Any `claude` flag, e.g. --model fable, --effort xhigh. Empty inherits."
                    : "Any flag of the `\(Agents.adapter(for: agent)?.executable ?? agent.rawValue)` command. Empty inherits.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            // Config summary
            if let project = selectedProject {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Will be set up with:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !project.filesToCopy.isEmpty {
                        Label("Copy: \(project.filesToCopy.joined(separator: ", "))", systemImage: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if !project.symlinkPaths.isEmpty {
                        Label("Symlink: \(project.symlinkPaths.joined(separator: ", "))", systemImage: "link")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if !project.setupCommands.isEmpty {
                        Label("Run: \(project.setupCommands.joined(separator: ", "))", systemImage: "terminal")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if let error = errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Spacer()

            // Progress or actions
            if isCreating {
                HStack {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text(appState.worktreeSetupStatus ?? "Setting up...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isCreating)
                Spacer()
                Button("Create Session") { createWorktree() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedProject == nil || branchName.isEmpty || baseBranch.isEmpty || isCreating || checkingSandbox || problem != nil)
            }
        }
    }

    private func loadBranches() {
        guard let project = selectedProject else {
            branches = []
            return
        }
        Task {
            do {
                let result = try await git.listBranches(repoPath: project.repositoryPath)
                await MainActor.run {
                    branches = result
                    // Default to current branch or "main"
                    baseBranch = result.first(where: { $0.isCurrent })?.name
                        ?? result.first(where: { $0.name == "main" })?.name
                        ?? result.first?.name
                        ?? "main"
                }
            } catch {
                await MainActor.run { branches = [] }
            }
        }
    }

    private func createWorktree() {
        guard let project = selectedProject else { return }

        isCreating = true
        errorMessage = nil

        Task {
            do {
                try await appState.createWorktreeSession(
                    project: project,
                    branchName: branchName,
                    baseBranch: baseBranch,
                    agent: agent,
                    agentFlags: chosen.wrappedValue.ownFlags,
                    sandboxBackend: chosen.wrappedValue.sandbox
                )
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run {
                    isCreating = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
