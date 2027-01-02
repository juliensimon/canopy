import Foundation

/// Canopy's own sandbox: its files, its rules, and how Claude signs in inside it.
extension AppState {
    var sandboxRoot: String { configDir.appendingPath("v2/sandbox") }
    func sandboxFiles(of id: UUID) -> SandboxFiles { SandboxFiles(id: id, in: sandboxRoot) }
    func removeSandbox(of id: UUID) {
        closePipe(of: id)
        sandboxFiles(of: id).remove()
    }

    func sandboxProfile(for session: SessionInfo) -> SandboxProfile {
        guard let agent = Agents.adapter(for: session.agent) else { return SandboxProfile() }
        return SandboxRules.profile(
            agent: agent, folder: session.workingDirectory, files: sandboxFiles(of: session.id),
            configDir: configDir, added: sandboxFolders(for: session), in: knownEnvironment)
    }

    /// What the person added to the sandbox. A folder that is not there, such as
    /// one on another disk, is left out: made later, it could be a link.
    func sandboxFolders(for session: SessionInfo) -> SandboxFolders {
        let saved = savedFolders(for: session)
        return SandboxFolders(
            writable: saved.writable.filter { SandboxRules.problem(withWritable: $0, configDir: configDir, in: knownEnvironment) == nil },
            hidden: saved.hidden)
    }

    private func savedFolders(for session: SessionInfo) -> SandboxFolders {
        let project = projects.first { $0.id == session.projectId }
        return SandboxFolders(
            writable: settings.sandboxWritable + (project?.sandboxWritable ?? []),
            hidden: settings.sandboxHidden + (project?.sandboxHidden ?? []))
    }

    /// They were fine when they were chosen. A link can have taken the place of
    /// one since, or the file was edited by hand.
    private func problemWithFolders(of session: SessionInfo, _ agent: any AgentAdapter) -> String? {
        let saved = savedFolders(for: session)
        let needed = [session.workingDirectory] + agent.ownFiles(in: knownEnvironment).state
            + [knownEnvironment.executables[agent.kind]].compactMap { $0 }
        let problem = saved.writable.lazy.filter(FileManager.default.fileExists(atPath:))
            .compactMap { SandboxRules.problem(withWritable: $0, configDir: self.configDir, in: self.knownEnvironment) }.first
            ?? saved.hidden.lazy.compactMap { SandboxRules.problem(withHidden: $0, needed: needed, in: self.knownEnvironment) }.first
        return problem.map { "The sandbox can't be set up with the folders in your settings. \($0) Change them in the project's settings or in Canopy's, then try again." }
    }

    /// The agent's settings may be elsewhere then, and would not be protected.
    private var shellDidNotAnswer: String? {
        knownEnvironment.isComplete ? nil
            : "Your shell did not tell Canopy in time where the agents keep their files, which the sandbox has to know. Try again."
    }

    func confine(_ session: SessionInfo, _ agent: any AgentAdapter, flags: String) -> Confinement {
        if let shellDidNotAnswer { return .refuse(shellDidNotAnswer) }
        let folder = session.workingDirectory
        if SandboxBackend.isUnsafeContainerWorkingDirectory(folder, home: knownEnvironment.home) {
            return .refuse("Canopy's sandbox can't run in your home folder or above it, because an agent may change everything in its folder. Use a project folder, or turn the sandbox off.")
        }
        // A shell alone can run an alias, and the sandbox is not one.
        if knownEnvironment.executables[agent.kind] == nil, knownEnvironment.shellOnly.contains(agent.kind) {
            return .refuse("\(agent.displayName) is only an alias or a function in your shell, and the sandbox can start only programs. Install it, or turn the sandbox off.")
        }
        if let problem = problemWithFolders(of: session, agent) { return .refuse(problem) }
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

    // MARK: - Claude's sign-in

    /// Claude keeps its sign-in in the Keychain, which the sandbox closes.
    enum ClaudeSignIn {
        /// A key in the environment, a helper in the settings, a cloud.
        case itsOwn
        case token
        /// Why it cannot start, in words for the user.
        case missing(String)
        case unreadable(String)
    }

    /// Finds out how a sandboxed Claude is going to be signed in, after
    /// `prepareSandbox`. With a token, the pipe for it is there then.
    func claudeSignIn(for session: SessionInfo) async -> ClaudeSignIn {
        let store = claudeToken
        do {
            // Apart, because macOS may ask the person first.
            if let token = try await Task.detached(operation: { try store.read() }).value {
                closePipe(of: session.id)
                secretPipes[session.id] = try SecretPipe(path: sandboxFiles(of: session.id).token, secret: token)
                return .token
            }
        } catch {
            return .unreadable("Canopy could not get Claude's token for the sandbox, so Claude was not started. \(error.localizedDescription)")
        }
        return await isClaudeSignedOut(session)
            ? .missing("In the sandbox, Claude needs a sign-in of its own. The usual one is in your Keychain, which the sandbox closes.") : .itsOwn
    }

    /// Asked in the same sandbox and the same folder. Only a clear no counts:
    /// without an answer Claude starts, and says itself what is wrong.
    private func isClaudeSignedOut(_ session: SessionInfo) async -> Bool {
        guard case .run(_, let variables) = confine(session, ClaudeAdapter(), flags: "") else { return false }
        let launcher = SandboxRules.launcher(files: sandboxFiles(of: session.id), environment: variables, terminal: "/dev/null")
        let claude = SandboxBackend.shellSingleQuoted(knownEnvironment.executables[.claude] ?? "claude")
        return await SandboxChecker.exitCode(
            of: "\(launcher) \(claude) auth status --json", in: session.workingDirectory, home: knownEnvironment.home) == 1
    }

    func closePipe(of id: UUID) { secretPipes.removeValue(forKey: id)?.close() }

    /// Saves the token and starts every tab that waits for it. Returns what is
    /// wrong with it.
    func saveClaudeToken(_ text: String) async -> String? {
        // A terminal breaks it into lines.
        let token = text.filter { !$0.isWhitespace }
        guard !token.hasPrefix("sk-ant-api") else {
            return "This is an API key. Put it in your shell's ANTHROPIC_API_KEY instead, or paste the token that `claude setup-token` prints."
        }
        guard token.wholeMatch(of: #/[A-Za-z0-9._~+/-]+=*/#) != nil else {
            return "Paste only the token that `claude setup-token` prints. It starts with sk-ant-oat."
        }
        let store = claudeToken
        do { try await Task.detached { try store.save(token) }.value } catch { return error.localizedDescription }
        for (id, terminal) in terminalSessions where terminal.claudeTokenNeeded { retrySession(id) }
        return nil
    }
}
