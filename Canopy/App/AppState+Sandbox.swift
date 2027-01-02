import Foundation

/// Canopy's own sandbox: its files, its rules, and how Claude signs in inside it.
extension AppState {
    var sandboxRoot: String { configDir.appendingPath("v2/sandbox") }
    func sandboxFiles(of id: UUID) -> SandboxFiles { SandboxFiles(id: id, in: sandboxRoot) }
    func removeSandbox(of id: UUID) {
        closePipe(of: id)
        sandboxFiles(of: id).remove()
    }

    func sandboxProfile(for session: SessionInfo, repositories: [String]? = nil, sshSocket: String? = nil) -> SandboxProfile {
        guard let agent = Agents.adapter(for: session.agent) else { return SandboxProfile() }
        return SandboxRules.profile(
            agent: agent, folder: session.realDirectory ?? SandboxBackend.realResolvedPath(session.workingDirectory), files: sandboxFiles(of: session.id),
            configDir: configDir, added: sandboxAdditions(for: session), repositories: repositories, sshSocket: sshSocket, in: knownEnvironment)
    }

    /// What the person added to the sandbox. A folder that is not there, such as
    /// one on another disk, is left out: made later, it could be a link.
    func sandboxAdditions(for session: SessionInfo) -> SandboxAdditions {
        let saved = savedAdditions(for: session)
        return SandboxAdditions(
            writable: saved.writable.filter { SandboxRules.problem(withWritable: $0, configDir: configDir, in: knownEnvironment) == nil },
            hidden: saved.hidden, allowsPush: saved.allowsPush)
    }

    private func savedAdditions(for session: SessionInfo) -> SandboxAdditions {
        let project = projects.first { $0.id == session.projectId }
        return SandboxAdditions(
            writable: settings.sandboxWritable + (project?.sandboxWritable ?? []),
            hidden: settings.sandboxHidden + (project?.sandboxHidden ?? []),
            allowsPush: project?.sandboxAllowsPush ?? false)
    }

    /// They were fine when they were chosen. A link can have taken the place of
    /// one since, or the file was edited by hand.
    private func problemWithFolders(of session: SessionInfo, _ agent: any AgentAdapter) -> String? {
        let saved = savedAdditions(for: session)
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
            let access = sandboxAdditions(for: session).allowsPush ? await pushAccess() : nil
            // Can take a second or two in a large folder.
            let added = sandboxAdditions(for: session).writable
            let repositories = await Task.detached { SandboxRules.repositories(in: added) }.value
            // Asking took time.
            if let reason = leadsElsewhere(session) { return reason }
            try sandboxFiles(of: session.id).write(sandboxProfile(for: session, repositories: repositories, sshSocket: access?.sshSocket).text)
            try prepareGitHub(for: session, access)
            return nil
        } catch {
            return "Canopy could not set up the sandbox, so \(session.agent.displayName) was not started (\(error.localizedDescription))."
        }
    }

    /// Everything an Apple container needs before it starts.
    /// - Returns: why it can't start, in words for the user.
    func prepareContainer(for session: SessionInfo) -> String? {
        let files = sandboxFiles(of: session.id)
        let place = session.realDirectory ?? session.workingDirectory
        if let reason = leadsElsewhere(session) { return reason }
        do {
            let mounts = try ContainerMounts(
                folder: place, repositories: extraMountPaths(for: session), environment: knownEnvironment,
                own: configDir.appendingPath("v2/container"), copies: files.folder).mounts
            let run = SandboxBackend.containerRun(
                disableAltScreen: settings.disableAltScreen, vmName: vm(for: session)?.name,
                folder: place, mounts: mounts)
            let quoted = SandboxBackend.shellSingleQuoted(place)
            try """
                [ "$(/bin/realpath \(quoted))" = \(quoted) ] || { echo "This tab's folder leads somewhere else now. Claude was not started."; exit 1; }
                exec \(run) "$@"

                """.write(toFile: files.container, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return "Canopy could not set up the container, so Claude was not started. \(error.localizedDescription)"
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
        let launcher = SandboxRules.launcher(files: sandboxFiles(of: session.id), environment: variables, terminal: "/dev/null",
            allowsPush: sandboxAdditions(for: session).allowsPush)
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

    // MARK: - Pushing

    /// What the person pushes with, which their shell knows. Either can be
    /// missing: `ssh` and `gh` say so themselves then.
    private func pushAccess() async -> (sshSocket: String?, gitHubToken: String?) {
        let (begin, end) = ("canopy-push-begin", "canopy-push-end")
        let answer = await AgentEnvironment.ask(
            "printf '\\n%s\\n%s\\n' '\(begin)' \"$SSH_AUTH_SOCK\"; gh auth token --hostname github.com 2>/dev/null; printf '\\n%s\\n' '\(end)'",
            until: end, home: knownEnvironment.home, deadline: 10)
        let lines = answer.components(separatedBy: "\n").drop { $0 != begin }.dropFirst().prefix { $0 != end }
        return (
            lines.first,
            lines.dropFirst().first { $0.wholeMatch(of: #/[A-Za-z0-9_.-]{20,}/#) != nil })
    }

    /// `gh` keeps its sign-in in the Keychain too. Not handed on in a variable,
    /// as it could be: agents that may not push can read those of this one. Not
    /// through a pipe either, because `gh` can run several times at once. Only
    /// this session's agent and programs without a sandbox can read the file,
    /// and those can ask `gh` itself.
    private func prepareGitHub(for session: SessionInfo, _ access: (sshSocket: String?, gitHubToken: String?)?) throws {
        let files = FileManager.default, folder = sandboxFiles(of: session.id).gitHub
        try? files.removeItem(atPath: folder)
        guard let access else { return }
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try (URL(fileURLWithPath: folder) as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
        // Without its version `gh` would want to change the file.
        try "version: \"1\"\n".write(toFile: folder + "/config.yml", atomically: true, encoding: .utf8)
        guard let token = access.gitHubToken else { return }
        // That name fits every account.
        let hosts = """
            github.com:
                users:
                    x-access-token:
                        oauth_token: \(token)
                oauth_token: \(token)
                user: x-access-token

            """
        guard files.createFile(atPath: folder + "/hosts.yml", contents: Data(hosts.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// At the end, and at the start for what a crash has left.
    func removeGitHubSignIns() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: sandboxRoot)) ?? [] {
            try? FileManager.default.removeItem(atPath: sandboxRoot + "/" + name + "/gh")
        }
    }
}
