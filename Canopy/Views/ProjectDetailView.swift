import SwiftUI

/// Shown in the right panel when a project is selected but no session is active.
/// Displays project summary info and a prominent "New Worktree Session" button.
struct ProjectDetailView: View {
    let project: Project
    @EnvironmentObject var appState: AppState
    @State private var worktrees: [WorktreeInfo] = []
    @State private var branches: [BranchInfo] = []
    @State private var currentBranch: String = ""
    @State private var isLoading = true
    @State private var worktreeToDelete: WorktreeInfo?
    @State private var deleteWarning: String = ""
    @State private var worktreeToMerge: WorktreeInfo?
    @State private var deleteError: String?
    @State private var showNewWorktree = false
    @State private var openPRs: [GitPRInfo] = []
    @State private var worktreeDiffStats: [String: GitDiffStat] = [:]
    @State private var worktreeCollisions: [String: WorktreeCollisionReport] = [:]
    private var git: GitService { appState.git }

    var projectSessions: [SessionInfo] {
        appState.sessions.filter { $0.projectId == project.id }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Header
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(ProjectColor.color(for: project.colorIndex))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name)
                            .font(.title2)
                            .fontWeight(.bold)
                        Text(project.repositoryPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Spacer()

                    // Creating a worktree is no longer the differentiated
                    // capability -- `claude -w --tmux` does that, free and
                    // cross-platform. Watching several at once is. So this
                    // moves out of the content's lead position and into the
                    // header as a secondary action.
                    Button(action: { showNewWorktree = true }) {
                        Label("New Worktree Session", systemImage: "arrow.triangle.branch")
                    }
                    .controlSize(.large)
                }

                // Cross-worktree collisions lead, because nothing upstream
                // reports them and Claude Code now creates more unwatched
                // worktrees, not fewer.
                collisionSummary

                Divider()

                // Git info
                if isLoading {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text("Loading repository info...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    gitInfoSection
                }

                if let error = deleteError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                // Pull requests
                if !isLoading {
                    pullRequestsSection
                }

                // Configuration
                configSection
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
        .task {
            await loadGitInfo()
        }
        .sheet(isPresented: $showNewWorktree) {
            WorktreeSheet(preselectedProjectId: project.id)
                .environmentObject(appState)
        }
        .alert("Delete Worktree?", isPresented: Binding(
            get: { worktreeToDelete != nil },
            set: { if !$0 { worktreeToDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let wt = worktreeToDelete {
                    deleteWorktree(wt)
                }
            }
            Button("Cancel", role: .cancel) { worktreeToDelete = nil }
        } message: {
            Text("This will permanently remove the worktree at:\n\(worktreeToDelete?.path ?? "")\n\n\(deleteWarning)")
        }
        .sheet(item: $worktreeToMerge) { wt in
            if let branch = wt.branch {
                MergeWorktreeSheet(
                    project: project,
                    worktreePath: wt.path,
                    branchName: branch
                )
                .environmentObject(appState)
            }
        }
    }

    private func prepareDelete(_ wt: WorktreeInfo) {
        Task {
            var warnings: [String] = []

            let hasChanges = await git.worktreeHasChanges(worktreePath: wt.path)
            if hasChanges {
                warnings.append("⚠️ This worktree has uncommitted changes that will be lost.")
            }

            if let branch = wt.branch {
                let unmerged = await git.branchHasUnmergedCommits(
                    repoPath: project.repositoryPath,
                    branch: branch
                )
                if unmerged {
                    warnings.append("⚠️ Branch \"\(branch)\" has commits not merged into main.")
                }
            }

            await MainActor.run {
                deleteWarning = warnings.isEmpty
                    ? "This cannot be undone."
                    : warnings.joined(separator: "\n") + "\n\nThis cannot be undone."
                worktreeToDelete = wt
            }
        }
    }

    private func deleteWorktree(_ wt: WorktreeInfo) {
        // Close any session using this worktree
        if let session = sessionForWorktree(wt) {
            appState.performCloseSession(id: session.id)
        }

        Task {
            do {
                try await git.removeWorktree(repoPath: project.repositoryPath, worktreePath: wt.path)
                // Also delete the branch
                if let branch = wt.branch {
                    try? await git.deleteBranch(repoPath: project.repositoryPath, branch: branch)
                }
                await MainActor.run {
                    worktrees.removeAll { $0.id == wt.id }
                    deleteError = nil
                }
            } catch {
                await MainActor.run {
                    deleteError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Git Info

    private var gitInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Repository", icon: "arrow.triangle.branch")

            if !currentBranch.isEmpty {
                infoRow("Current branch", currentBranch)
            }

            infoRow("Branches", "\(branches.count)")

            if !worktrees.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Worktrees")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !unopenedWorktrees.isEmpty {
                            Button(action: openAllWorktrees) {
                                Label("Open All", systemImage: "play.circle.fill")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    ForEach(worktrees) { wt in
                        worktreeRow(wt)
                    }
                }
            }
        }
    }

    // MARK: - Pull Requests

    @ViewBuilder
    private var pullRequestsSection: some View {
        if !openPRs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("Pull Requests", icon: "arrow.triangle.pull")

                ForEach(openPRs) { pr in
                    Button(action: {
                        if let url = URL(string: pr.url) {
                            NSWorkspace.shared.open(url)
                        }
                    }) {
                        HStack(spacing: 8) {
                            Text("#\(pr.number)")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 50, alignment: .leading)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(pr.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text(pr.headBranch)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if pr.isDraft {
                                Text("draft")
                                    .font(.system(size: 9, weight: .medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.15))
                                    .cornerRadius(3)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tooltip(pr.url)
                }
            }
        }
    }

    // MARK: - Configuration

    private var configSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Worktree Configuration", icon: "gearshape")

            if !project.filesToCopy.isEmpty {
                configRow("Files to copy", project.filesToCopy)
            }
            if !project.symlinkPaths.isEmpty {
                configRow("Symlinked dirs", project.symlinkPaths)
            }
            if !project.setupCommands.isEmpty {
                configRow("Setup commands", project.setupCommands)
            }
            if project.filesToCopy.isEmpty && project.symlinkPaths.isEmpty && project.setupCommands.isEmpty {
                Text("No worktree configuration set.")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Worktree Row

    /// Returns the active session for a worktree path, if any.
    private func sessionForWorktree(_ wt: WorktreeInfo) -> SessionInfo? {
        appState.sessions.first { $0.worktreePath == wt.path }
    }

    /// True if this worktree is the project's main checkout — its path matches
    /// the repository path, resolving symlinks.
    private func isMainWorktree(_ wt: WorktreeInfo) -> Bool {
        GitService.samePath(wt.path, project.repositoryPath)
    }

    /// Tooltip text for a worktree's collision badge: one line per colliding
    /// sibling branch, listing its hard (conflict) and watch (shared-surface) files.
    /// One line naming how many branches would collide, shown only when there
    /// is something to say. The per-row badges stay -- this is the "look here
    /// first" summary the layout previously gave to the create button.
    @ViewBuilder
    private var collisionSummary: some View {
        let reports = worktreeCollisions.values.filter { !$0.isEmpty }
        if !reports.isEmpty {
            let hard = reports.filter { $0.hardCount > 0 }.count
            let watch = reports.count - hard
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(hard > 0 ? .red : .orange)
                Text(Self.collisionSummaryText(hard: hard, watch: watch))
                    .font(.subheadline)
                Spacer()
            }
            .padding(10)
            .background((hard > 0 ? Color.red : Color.orange).opacity(0.1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    /// nonisolated: a pure string function with no actor state. SwiftUI
    /// infers @MainActor on the View, and whether a synchronous call from a
    /// non-isolated test is allowed differs by Swift version -- this compiled
    /// locally and failed on CI. Saying it explicitly removes the ambiguity.
    nonisolated static func collisionSummaryText(hard: Int, watch: Int) -> String {
        var parts: [String] = []
        if hard > 0 {
            parts.append("\(hard) branch\(hard == 1 ? "" : "es") would conflict on merge")
        }
        if watch > 0 {
            parts.append("\(watch) share\(watch == 1 ? "s" : "") a high-stakes surface")
        }
        return parts.joined(separator: ", ")
    }

    private func collisionTooltip(_ report: WorktreeCollisionReport) -> String {
        let lines = report.collisions.map { c in
            var parts: [String] = []
            if !c.conflictingFiles.isEmpty {
                parts.append("will conflict: \(c.conflictingFiles.joined(separator: ", "))")
            }
            if !c.sharedSurfaceFiles.isEmpty {
                parts.append("shared surface: \(c.sharedSurfaceFiles.joined(separator: ", "))")
            }
            return "\(c.branch) — \(parts.joined(separator: "; "))"
        }
        // The badge can't run the textual layer on old git; say so rather than
        // imply a clean hard-conflict check (the panel carries the same caveat).
        let caveat = report.textualCheckAvailable
            ? ""
            : "⚠︎ textual conflict check unavailable — shared-surface overlaps only\n"
        return caveat + lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func worktreeRow(_ wt: WorktreeInfo) -> some View {
        let existingSession = sessionForWorktree(wt)
        let isMain = isMainWorktree(wt)

        HStack(spacing: 8) {
            Image(systemName: isMain ? "house" : "arrow.triangle.branch")
                .font(.system(size: 10))
                .foregroundStyle(existingSession != nil ? .green : .blue)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(wt.branch ?? "detached")
                        .font(.system(size: 12, weight: .medium))
                    if isMain {
                        Text("main")
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15))
                            .cornerRadius(3)
                    }
                    // Inline diff stat
                    if let diff = worktreeDiffStats[wt.path] {
                        if diff.isClean {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8))
                                .foregroundStyle(.green)
                                .tooltip("Working tree clean")
                        } else {
                            HStack(spacing: 2) {
                                if diff.insertions > 0 {
                                    Text("+\(diff.insertions)")
                                        .foregroundStyle(.green)
                                }
                                if diff.deletions > 0 {
                                    Text("−\(diff.deletions)")
                                        .foregroundStyle(.red)
                                }
                            }
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .tooltip(diff.changedFiles.isEmpty
                                ? "\(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") changed"
                                : diff.changedFiles.joined(separator: "\n"))
                        }
                    }

                    // Cross-worktree collision badge (advisory)
                    if let branch = wt.branch,
                       let report = worktreeCollisions[branch], !report.isEmpty {
                        HStack(spacing: 2) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                            Text("\(report.collisions.count)")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(report.hardCount > 0 ? .red : .orange)
                        .tooltip(collisionTooltip(report))
                    }
                }
                HStack(spacing: 4) {
                    if let base = wt.baseBranch {
                        Text("from \(base)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Text(abbreviatePath(wt.path))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Button(action: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(wt.path, forType: .string)
                    }) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy path")
                }
            }

            Spacer()

            if existingSession != nil {
                HStack(spacing: 4) {
                    Circle()
                        .fill(.green)
                        .frame(width: 6, height: 6)
                    Text("Running")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            } else {
                // A click opens it with the project's agent.
                Menu {
                    ForEach(AgentChoice.all(in: appState.agentEnvironment, sandbox: sandbox(for: .claude))) { choice in
                        Button("Open with \(choice.label)") { resumeWorktree(wt, agent: choice.kind) }
                            .disabled(!choice.canBeChosen || !sandbox(for: choice.kind).supports(choice.kind))
                    }
                } label: {
                    Label("Open", systemImage: "play.circle")
                        .font(.system(size: 11))
                } primaryAction: {
                    resumeWorktree(wt)
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()

                // Merge button (not for main worktree)
                if !isMain, let _ = wt.branch {
                    Button(action: { worktreeToMerge = wt }) {
                        Image(systemName: "arrow.merge")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Merge & Finish")
                }

                // Delete button (not for main worktree)
                if !isMain {
                    Button(role: .destructive, action: { prepareDelete(wt) }) {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(existingSession != nil ? Color.green.opacity(0.05) : Color.clear)
        )
    }

    private func sandbox(for agent: AgentKind) -> SandboxBackend {
        appState.settings.sandboxChoice(for: agent, in: project).backend ?? .off
    }

    /// Worktrees that don't have an active session yet.
    private var unopenedWorktrees: [WorktreeInfo] {
        worktrees.filter { sessionForWorktree($0) == nil }
    }

    /// Opens sessions for all worktrees that aren't already running.
    private func openAllWorktrees() {
        for wt in unopenedWorktrees {
            resumeWorktree(wt)
        }
    }

    /// Creates a session in an existing worktree directory (no git worktree add).
    private func resumeWorktree(_ wt: WorktreeInfo, agent: AgentKind? = nil) {
        // Started here, because only the tab in front is ever shown.
        appState.startSession(
            appState.openWorktreeSession(project: project, worktreePath: wt.path, branch: wt.branch, agent: agent))
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.headline)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
        }
    }

    private func configRow(_ label: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(items.joined(separator: ", "))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
        }
    }


    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var display = path
        if display.hasPrefix(home) {
            display = "~" + display.dropFirst(home.count)
        }
        return display
    }

    private func loadGitInfo() async {
        do {
            async let w = git.listWorktrees(repoPath: project.repositoryPath)
            async let b = git.listBranches(repoPath: project.repositoryPath)
            async let c = git.currentBranch(repoPath: project.repositoryPath)
            async let p = git.openPRs(repoPath: project.repositoryPath, branch: nil)

            var wts = try await w
            branches = try await b
            currentBranch = try await c
            openPRs = await p

            // Resolve base branches for non-main worktrees
            for i in wts.indices {
                if let branch = wts[i].branch, branch != currentBranch {
                    wts[i].baseBranch = await git.baseBranch(for: branch, repoPath: project.repositoryPath)
                }
            }
            worktrees = wts

            // Fetch diff stats for each worktree in parallel
            await withTaskGroup(of: (String, GitDiffStat?).self) { group in
                for wt in wts {
                    group.addTask {
                        let stat = await git.diffStat(repoPath: wt.path)
                        return (wt.path, stat)
                    }
                }
                for await (path, stat) in group {
                    if let stat = stat {
                        worktreeDiffStats[path] = stat
                    }
                }
            }

            // Cross-worktree collision pre-flight for the ambient row badges:
            // each non-main worktree branch vs the others, off the main branch.
            let collisionBranches = wts.compactMap(\.branch).filter { $0 != currentBranch }
            // Anchor the heuristic to the real trunk (main/master/develop) rather
            // than whatever branch the main worktree happens to be checked out on
            // — otherwise "changed since base" is computed against the wrong base.
            let collisionBase = await git.baseBranch(for: currentBranch, repoPath: project.repositoryPath) ?? currentBranch
            worktreeCollisions = await git.collisionReports(
                branches: collisionBranches, base: collisionBase, repoPath: project.repositoryPath
            )
        } catch {
            // Silently handle — repo might not be accessible
        }
        isLoading = false
    }
}
