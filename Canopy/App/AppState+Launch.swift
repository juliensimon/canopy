import AppKit
import SwiftTerm

/// What a tab runs when it starts.
enum LaunchPlan: Equatable {
    /// `assignedId` is set when Canopy chose the id of a new conversation.
    case run(command: String, assignedId: String?)
    /// Why it starts nothing, in words for the user.
    case refuse(String)
}

/// Starting sessions: which sandbox, which command, and when not to.
extension AppState {
    // MARK: - Installed agents

    /// Asks the shell once; later calls get the same answer. If there was none
    /// in time, a later call asks again.
    @discardableResult
    func loadAgentEnvironment(again: Bool = false) async -> AgentEnvironment {
        if !again, let agentEnvironment, agentEnvironment.isComplete || Date().timeIntervalSince(shellAskedAt) < environmentPause { return agentEnvironment }
        let load = (again ? nil : environmentLoad) ?? Task { await askLoginShell() }
        environmentLoad = load
        let loaded = await load.value
        if environmentLoad == load { environmentLoad = nil }
        shellAskedAt = Date()
        agentEnvironment = loaded
        return loaded
    }

    /// What is known now, without waiting.
    private var knownEnvironment: AgentEnvironment {
        agentEnvironment ?? AgentEnvironment(home: NSHomeDirectory(), isComplete: false)
    }

    // MARK: - Starting

    /// Starts a session's shell and agent, whether or not its tab is showing.
    /// Does nothing the second time.
    func startSession(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let terminal = terminalSession(for: session)
        guard !terminal.hasCompletedSetup else { return }
        terminal.hasCompletedSetup = true
        terminal.onProcessExit = { [weak self] in self?.closeSession(id: $0, force: true) }
        Task { await launch(id, in: terminal) }
    }

    /// For a tab that did not start: the folder is back, the agent is installed,
    /// another sandbox is chosen.
    func retrySession(_ id: UUID) {
        guard let terminal = terminalSessions[id], terminal.launchRefusal != nil else { return }
        terminal.launchRefusal = nil
        terminal.hasCompletedSetup = false
        agentEnvironment = nil
        environmentLoad = nil
        startSession(id)
    }

    private func launch(_ id: UUID, in terminal: TerminalSession) async {
        func current() -> SessionInfo? { sessions.first { $0.id == id } }
        guard let asked = current() else { return }
        let project = projects.first { $0.id == asked.projectId }
        guard project?.shouldAutoStartClaude(globalSettings: settings) ?? settings.autoStartClaude else {
            // Only a shell, but never in another folder than the one it names.
            if let reason = missingFolder(asked) { terminal.launchRefusal = reason; return }
            terminal.runningSandbox = .off
            _ = terminal.start(frame: newTerminalFrame)
            return
        }

        await loadAgentEnvironment()
        await dropGuessIfRunning(id)
        // Closed while waiting.
        guard let session = current(), terminalSessions[id] === terminal else { return }
        switch launchPlan(for: session) {
        case .refuse(let reason):
            terminal.launchRefusal = reason
        case .run(let command, let assignedId):
            if sandboxBackend(for: session) == .canopy, let reason = await prepareSandbox(for: session) {
                terminal.launchRefusal = reason
                return
            }
            guard current() != nil, terminalSessions[id] === terminal else { return removeSandbox(of: id) }
            // Save BEFORE the command is sent: a crash in between must not leave
            // the agent holding an id that Canopy has forgotten, which the next
            // launch would then collide with ("Session ID ... is already in use").
            if let assignedId { assignConversationId(assignedId, to: id) }
            let backend = sandboxBackend(for: session)
            terminal.runningSandbox = backend
            terminal.vm = vm(for: session)
            _ = terminal.start(frame: newTerminalFrame)
            // A daemon that stopped after the project was configured (e.g. a
            // reboot) would otherwise surface a cryptic runtime error in the
            // terminal instead of an actionable hint.
            let status = await SandboxChecker.check(backend: backend)
            if status == .available, let vm = terminal.vm {
                // One left by a crash would keep its agent going, and its name
                // can stop this one from starting.
                _ = await SandboxChecker.succeeds(vm.stopCommand)
            }
            try? await Task.sleep(for: .milliseconds(500))
            terminal.sendCommand(SandboxBackendUI.launchCommand(for: status, command: command))
        }
    }

    /// The newest conversation of a folder can be one that Claude is in now:
    /// outside Canopy, or in a tab that has just been told to `/clear`.
    private func dropGuessIfRunning(_ id: UUID) async {
        guard guessedConversations.contains(id) else { return }
        let running = await fetchClaudeAgents() ?? []
        guard guessedConversations.remove(id) != nil,
              let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if running.contains(where: { isSame($0.sessionId, sessions[index].agentSessionId) }) {
            sessions[index].agentSessionId = nil
        }
        saveSessions()
    }

    /// The size of a terminal already on screen, so that an agent started in the
    /// background does not draw for another width first.
    private var newTerminalFrame: CGRect {
        terminalSessions.values.compactMap { $0.terminalView?.frame }.first { $0.width > 50 && $0.height > 50 }
            ?? CGRect(x: 0, y: 0, width: 800, height: 600)
    }

    private func missingFolder(_ session: SessionInfo) -> String? {
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: session.workingDirectory, isDirectory: &isFolder)
        return exists && isFolder.boolValue ? nil : "The folder \(session.workingDirectory) no longer exists."
    }

    // MARK: - What to run

    /// The command for a session, or why there is none. A session that cannot
    /// run as chosen starts nothing: not another agent, not another folder, and
    /// above all not without its sandbox.
    func launchPlan(for session: SessionInfo) -> LaunchPlan {
        guard let agent = Agents.adapter(for: session.agent) else {
            return .refuse("This version of Canopy doesn't know the agent “\(session.agent.rawValue)”.")
        }
        if let name = sandboxChoice(for: session).unknownName {
            let fix = session.sandboxChoice != nil
                ? "Close this tab and open the folder again with another sandbox."
                : "Choose another in the project's settings or in Canopy's, then try again."
            return .refuse("This version of Canopy can't run the saved sandbox (\(name)). \(fix)")
        }
        if let reason = missingFolder(session) { return .refuse(reason) }
        if session.projectId != nil, session.sandboxChoice == nil,
           !projects.contains(where: { $0.id == session.projectId }) {
            return .refuse("This tab's project is no longer in Canopy, so its sandbox setting is gone. Add the project again and open the folder from there.")
        }

        let backend = sandboxBackend(for: session)
        guard backend.supports(agent.kind) else {
            return .refuse("\(agent.displayName) can't run in this sandbox yet (\(backend.displayName)). Only Claude can. Open the folder again with the sandbox off, or with Claude.")
        }
        if backend == .appleContainer,
           SandboxBackend.isUnsafeContainerWorkingDirectory(session.workingDirectory) {
            // Mounting $HOME overlaps the ~/.claude mounts and breaks the VM
            // (silently empty workdir, or an unkillable hang).
            return .refuse("An Apple container can't run in your home folder or above it. Use a project folder, or turn the sandbox off.")
        }
        // A VM brings its own agent.
        if !backend.usesVM, knownEnvironment.isComplete, !knownEnvironment.isInstalled(agent.kind) {
            return .refuse("\(agent.displayName) is not installed. To install it, run:\n\(agent.installCommand)")
        }

        var flags = effectiveFlags(for: session), sandbox = ""
        if backend == .canopy {
            switch confine(session, agent, flags: flags) {
            case .refuse(let reason):
                return .refuse(reason)
            case .run(let own, let environment):
                flags = own
                sandbox = SandboxRules.launcher(files: sandboxFiles(of: session.id), environment: environment) + " "
            }
        }

        var (command, assignedId): (String, String?)
        if agent.kind == .claude {
            (command, assignedId) = claudeLaunchCommand(for: session, flags: flags)
        } else {
            let (conversation, newId) = conversation(for: session, agent: agent)
            assignedId = newId
            command = agent.command(launcher: agent.executable, flags: flags, conversation: conversation)
        }
        command = sandbox + command
        // The command is typed. A newline in it would be the Return key.
        if command.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return .refuse("The flags or a folder name of this session contain a control character, such as a line break.")
        }
        return .run(command: command, assignedId: assignedId)
    }

    // MARK: - Canopy's sandbox

    var sandboxRoot: String { configDir.appendingPath("v2/sandbox") }
    func sandboxFiles(of id: UUID) -> SandboxFiles { SandboxFiles(id: id, in: sandboxRoot) }
    func removeSandbox(of id: UUID) { sandboxFiles(of: id).remove() }

    func sandboxProfile(for session: SessionInfo) -> SandboxProfile {
        guard let agent = Agents.adapter(for: session.agent) else { return SandboxProfile() }
        return SandboxRules.profile(
            agent: agent, folder: session.workingDirectory, files: sandboxFiles(of: session.id),
            configDir: configDir, in: knownEnvironment)
    }

    /// The agent's settings may be elsewhere then, and would not be protected.
    private var shellDidNotAnswer: String? {
        knownEnvironment.isComplete ? nil
            : "Your shell did not tell Canopy in time where the agents keep their files, which the sandbox has to know. Try again."
    }

    private func confine(_ session: SessionInfo, _ agent: any AgentAdapter, flags: String) -> Confinement {
        if let shellDidNotAnswer { return .refuse(shellDidNotAnswer) }
        let folder = session.workingDirectory
        if SandboxBackend.isUnsafeContainerWorkingDirectory(folder, home: knownEnvironment.home) {
            return .refuse("Canopy's sandbox can't run in your home folder or above it, because an agent may change everything in its folder. Use a project folder, or turn the sandbox off.")
        }
        // A shell alone can run an alias, and the sandbox is not one.
        if knownEnvironment.executables[agent.kind] == nil, knownEnvironment.shellOnly.contains(agent.kind) {
            return .refuse("\(agent.displayName) is only an alias or a function in your shell, and the sandbox can start only programs. Install it, or turn the sandbox off.")
        }
        let repository = SandboxRules.git(of: folder).folder.map { ($0 as NSString).deletingLastPathComponent }
        let folders = [SandboxBackend.realResolvedPath(folder)] + [repository].compactMap { $0 }
        return agent.confinement(
            flags: flags, folders: folders.reduce(into: []) { if !$0.contains($1) { $0.append($1) } },
            temporary: sandboxFiles(of: session.id).temporary, in: knownEnvironment)
    }

    /// Writes what the command needs. Returns why the sandbox cannot be used.
    func prepareSandbox(for session: SessionInfo) async -> String? {
        if !isSandboxProven {
            if let reason = await proveSandbox() {
                return "Canopy's sandbox doesn't hold on this Mac, so \(session.agent.displayName) was not started. \(reason)"
            }
            isSandboxProven = true
        }
        // Also if another tab asks it again just now.
        if let shellDidNotAnswer { return shellDidNotAnswer }
        do {
            // Made now, or an agent could make them elsewhere, with settings in
            // them, and move them in.
            let own = Agents.adapter(for: session.agent)?.ownFiles(in: knownEnvironment)
            for folder in (own?.state ?? []) + (own?.needed ?? []) {
                try FileManager.default.createDirectory(
                    atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            // `withoutOverwriting`: it can be a sign-in.
            if let file = own?.neededFile, !FileManager.default.fileExists(atPath: file.path) {
                try Data(file.text.utf8).write(to: URL(fileURLWithPath: file.path), options: .withoutOverwriting)
                chmod(file.path, 0o600)
            }
            try sandboxFiles(of: session.id).write(sandboxProfile(for: session).text)
            return nil
        } catch {
            return "Canopy could not set up the sandbox, so \(session.agent.displayName) was not started (\(error.localizedDescription))."
        }
    }

    /// The conversation to open, and its id when Canopy chose it just now.
    private func conversation(
        for session: SessionInfo, agent: any AgentAdapter
    ) -> (Conversation, assignedId: String?) {
        let environment = knownEnvironment
        func exists(_ id: String) -> Bool? {
            agent.conversationExists(id, folder: session.workingDirectory, in: environment)
        }
        if let id = session.agentSessionId {
            if agent.isValidId(id), exists(id) != false { return (.resume(id: id), nil) }
            NSLog("Canopy: discarding unusable conversation id %@ for session %@", id, session.id.uuidString)
        }
        // The tab's own id, unless an earlier conversation of this tab has it.
        guard var id = agent.newConversationId(for: session.id) else { return (.new(id: nil), nil) }
        if exists(id) == true { id = agent.newConversationId(for: UUID()) ?? id }
        return (.new(id: id), id)
    }

    /// The flags a session's agent runs with: session → project → global,
    /// mirroring sandboxBackend(for:). `??` and not a blank check -- a session
    /// that explicitly sets "" means "no flags", which differs from inheriting.
    ///
    /// This is only the configured chain. Canopy also injects flags of its
    /// own (`--add-dir` for Claude worktree sessions), so what a session actually
    /// launches with is `effectiveClaudeFlags(for:)` -- use that for display.
    func agentFlags(for session: SessionInfo) -> String {
        let project = projects.first { $0.id == session.projectId }
        let agent = session.agent.rawValue
        return session.agentFlags ?? project?.agentFlags[agent] ?? settings.agentFlags[agent] ?? ""
    }

    /// The sandbox chosen for a session: its own, its project's, or the global
    /// one. The first that is set decides, also when this version does not know
    /// it. Falling through to the next one could mean "Off".
    func sandboxChoice(for session: SessionInfo) -> SandboxChoice {
        session.sandboxChoice
            ?? projects.first { $0.id == session.projectId }?.sandboxChoice
            ?? settings.sandboxChoice
    }

    /// The same as a backend, "Off" when it is unknown. Only for building and
    /// showing: `launchPlan` refuses an unknown one before anything starts.
    func sandboxBackend(for session: SessionInfo) -> SandboxBackend {
        sandboxChoice(for: session).backend ?? .off
    }

    /// The sandbox a running session is in, which a later change of settings
    /// does not alter. Before it starts, the one it would start in.
    func currentSandbox(for session: SessionInfo) -> SandboxBackend {
        terminalSessions[session.id]?.runningSandbox ?? sandboxBackend(for: session)
    }

    /// Builds the claude command for a session. The backend comes from the
    /// per-session resolution above; flags and image resolve through the
    /// normal project → global chain.
    ///
    /// Worktree sessions additionally mount the project's main repository:
    /// the worktree's `.git` file points there, so git inside the container
    /// is broken without it. Only for real worktrees -- a worktree is never
    /// inside the repo, so the mounts can't overlap (overlapping virtiofs
    /// mounts are silently dropped or hang the VM).
    /// Host paths a session needs mounted beyond its own working directory.
    ///
    /// Worktree sessions get the project's MAIN repository: a worktree's
    /// `.git` file points there, so without it every git operation inside a
    /// sandbox fails. Only for real worktrees, and never when it resolves to
    /// the working directory itself -- overlapping mounts are silently
    /// dropped or hang the VM.
    func extraMountPaths(for session: SessionInfo) -> [String] {
        guard session.worktreePath != nil,
              let repoPath = projects.first(where: { $0.id == session.projectId })?.repositoryPath,
              // /tmp vs /private/tmp spellings of the same directory must not
              // produce a duplicate mount.
              SandboxBackend.realResolvedPath(repoPath)
                  != SandboxBackend.realResolvedPath(session.workingDirectory)
        else { return [] }
        return [repoPath]
    }

    /// Every flag the session actually launches with, including the ones
    /// Canopy injects rather than the user configuring them.
    ///
    /// This is what Session Info shows. `agentFlags` alone would
    /// under-report: a worktree session also gets `--add-dir <main repo>`,
    /// so the sheet could read "None" for a command that carries flags.
    func effectiveClaudeFlags(for session: SessionInfo) -> String {
        // Mounting the main repo fixes the filesystem, but Claude Code's own
        // tool boundary is cwd-scoped independently of what is mounted:
        // verified on CLI 2.1.224, reading a main-repo file from a worktree
        // session under `--permission-mode manual` is refused outright.
        var flags = agentFlags(for: session)
        // Not with sbx, which starts Claude without permission checks. There
        // the flag only makes Claude ask, at every start and with "No" chosen,
        // whether to trust the folder.
        guard sandboxBackend(for: session) != .dockerSbx else { return flags }
        for path in extraMountPaths(for: session) {
            let resolved = SandboxBackend.realResolvedPath(path)
            if !resolved.isEmpty {
                flags += " --add-dir \(SandboxBackend.shellSingleQuoted(resolved))"
            }
        }
        return flags
    }

    /// As shown to the user, for any agent.
    func effectiveFlags(for session: SessionInfo) -> String {
        session.agent == .claude ? effectiveClaudeFlags(for: session) : agentFlags(for: session)
    }

    func claudeCommand(for session: SessionInfo, flags: String? = nil) -> String {
        let project = projects.first { $0.id == session.projectId }
        let extraMounts = extraMountPaths(for: session)
        return sandboxBackend(for: session).claudeCommand(
            claudeFlags: flags ?? effectiveClaudeFlags(for: session),
            sbxFlags: project?.sbxFlags ?? settings.sbxFlags,
            containerImage: project?.containerImage ?? settings.containerImage,
            containerFlags: project?.containerFlags ?? settings.containerFlags,
            extraMountPaths: extraMounts,
            disableAltScreen: settings.disableAltScreen,
            vmName: vm(for: session)?.name
        )
    }

    /// The VM this session's agent runs in, which ends only when Canopy stops
    /// it. nil when there is none, or when the person's own flags name it.
    func vm(for session: SessionInfo) -> SessionVM? {
        let project = projects.first { $0.id == session.projectId }
        let backend = sandboxBackend(for: session)
        switch backend {
        case .off, .canopy, .claudeNative:
            return nil
        case .appleContainer:
            guard !(project?.containerFlags ?? settings.containerFlags).contains("--name") else { return nil }
            return SessionVM(backend: backend, name: SandboxBackend.containerName(for: session.id))
        case .dockerSbx:
            guard !(project?.sbxFlags ?? settings.sbxFlags).contains("--name") else { return nil }
            // A second tab on the same folder gets its own, because stopping
            // a sandbox ends every agent in it.
            let taken = terminalSessions.filter { $0.key != session.id }.compactMap { $0.value.vm?.name }
            let first = SandboxBackend.dockerSandboxName(for: session.workingDirectory)
            var name = first, count = 1
            while taken.contains(name) { count += 1; name = "\(first)-\(count)" }
            return SessionVM(backend: backend, name: name)
        }
    }

    /// The full command used to launch `claude` for a session, plus the
    /// Claude session ID this call newly assigned (nil when none was).
    ///
    /// Three rules that are easy to get wrong:
    ///
    /// 1. `--session-id` and `--resume` are mutually exclusive absent
    ///    `--fork-session`, so exactly one is emitted.
    /// 2. Reusing a session ID in the same project directory aborts the CLI
    ///    ("Session ID <id> is already in use"). An app restart re-runs this
    ///    path with the same persisted `SessionInfo.id`, so once an id is
    ///    known the flags must swap to `--resume`.
    /// 3. `agentSessionId` is decoded straight from sessions.json and gets
    ///    interpolated into a shell command. The discovery path validates it
    ///    as a UUID; this one must too, or a junk value reaches the shell.
    ///
    /// The id is seeded from `SessionInfo.id` -- already a stable persisted
    /// per-tab UUID -- so there is no new Codable field and no migration.
    /// Uniqueness is scoped per project directory, so reuse across worktrees
    /// is a non-issue.
    func claudeLaunchCommand(for session: SessionInfo, flags: String? = nil) -> (command: String, assignedId: String?) {
        let claude = ClaudeAdapter()
        // Not for sbx, whose session files live inside the microVM where Canopy
        // cannot see them. The Apple container backend mounts ~/.claude.
        let (conversation, assignedId) = sandboxBackend(for: session).supportsResume
            ? conversation(for: session, agent: claude) : (.new(id: nil), nil)
        let command = claude.command(
            launcher: claudeCommand(for: session, flags: flags), flags: session.claudeNameFlag ?? "", conversation: conversation)
        return (command, assignedId)
    }
}
