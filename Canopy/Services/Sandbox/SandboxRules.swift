import Foundation

/// What the person added to the sandbox: folders that agents may change, files
/// and folders that they may not even read, and whether they may push.
struct SandboxAdditions: Equatable, Sendable {
    var writable: [String] = []
    var hidden: [String] = []
    var allowsPush = false
}

/// The places on a Mac that every sandboxed session is told about.
enum SandboxRules {
    /// What package managers and compilers keep between builds. Folders that
    /// also hold scripts or programs (`.gradle`, `Library/pnpm`) are not here.
    static func caches(home: String) -> [String] {
        [
            ".npm", ".bun/install/cache", "Library/Caches/Yarn", "Library/pnpm/store",
            ".cache/uv", ".cache/pip", "Library/Caches/pip",
            ".cache/clang", "Library/Caches/org.swift.swiftpm", "Library/org.swift.swiftpm",
            "Library/Developer/Xcode/DerivedData", "Library/Caches/CocoaPods",
            "go/pkg", "Library/Caches/go-build", ".cargo/registry", ".cargo/git",
            ".gradle/caches", ".m2/repository",
        ].map { home + "/" + $0 }
    }

    /// Keys, sign-ins, and what tells about the person. A missing one counts
    /// too: it can be made later.
    static func secrets(home: String) -> [String] {
        let files = [
            ".ssh", ".aws", ".azure", ".config/gcloud", ".kube", ".docker/config.json", ".gnupg", ".netrc",
            ".git-credentials", ".config/git/credentials", ".config/gh", ".config/op",
            ".npmrc", ".pypirc", ".cargo/credentials", ".cargo/credentials.toml", ".gem/credentials",
            ".terraform.d/credentials.tfrc.json", ".cache/huggingface/token", ".config/canopy",
            ".zsh_history", ".zsh_sessions", ".bash_history", ".bash_sessions", ".python_history", ".node_repl_history",
            ".psql_history", ".mysql_history", ".sqlite_history", ".local/share/fish/fish_history",
            "Library/Keychains", "Library/Cookies", "Library/Safari", "Library/Messages", "Library/Mail",
            "Library/Containers/com.apple.Safari",
        ]
        let browsers = [
            "Google/Chrome", "Chromium", "Firefox", "BraveSoftware", "Microsoft Edge", "Arc", "Vivaldi",
        ].map { "Library/Application Support/" + $0 }
        return (files + browsers).map { home + "/" + $0 }
    }

    /// Apple's library and `mktemp` ignore `TMPDIR`, so the shared folders stay
    /// writable. Except what programs outside run or trust from there:
    /// `xcrun_db` decides which compiler and git the whole Mac uses.
    static func temporary() -> (writable: [String], exceptPrefixes: [String]) {
        var writable = ["/private/tmp", "/private/var/tmp"]
        var except = [
            "/private/tmp/canopy-", "/private/tmp/claude-", "/private/tmp/tmux-", "/private/tmp/ssh-", "/private/tmp/com.apple.launchd.",
        ]
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0,
           let resolved = realpath(buffer, nil) {
            defer { free(resolved) }
            let folder = String(cString: resolved)
            writable.append(folder)
            except.append(folder + "/xcrun_db")
        }
        return (writable, except)
    }
}

// MARK: - One session

extension SandboxRules {
    /// What an agent in a folder may touch.
    static func profile(
        agent: any AgentAdapter, folder: String, files: SandboxFiles, configDir: String,
        added: SandboxAdditions = SandboxAdditions(), sshSocket: String? = nil, in environment: AgentEnvironment
    ) -> SandboxProfile {
        let own = agent.ownFiles(in: environment), git = git(of: folder), shared = temporary()
        let others = Agents.all.filter { $0.kind != agent.kind }.flatMap { $0.ownFiles(in: environment).credentials }
        return SandboxProfile(
            writable: [folder, files.temporary] + [git.folder].compactMap { $0 } + own.state + caches(home: environment.home),
            writablePrefixes: own.statePrefixes, added: added.writable,
            temporary: shared.writable, temporaryExceptPrefixes: shared.exceptPrefixes,
            protected: own.protected + own.state.flatMap { programs(in: $0, namedIn: own.protected, except: own.data) } + [git.pointer].compactMap { $0 },
            hidden: secrets(home: environment.home) + [configDir] + others + added.hidden,
            readable: added.allowsPush ? [files.gitHub] + publicSSH(home: environment.home) : [],
            gitFolder: git.folder, ownGitFolder: git.own,
            reachableSockets: [folder, files.temporary] + [sshSocket].compactMap { $0 })
    }

    /// The socket of the person's SSH agent, unless agents could put a link to
    /// another program's in its place.
    static func sshSocket(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let shared = temporary()
        var step = path
        while step.count > 1 {
            let isOpen = SandboxProfile.places(step).contains { place in
                shared.writable.contains { isInside(place, $0) && place != $0 } && !shared.exceptPrefixes.contains { place.hasPrefix($0) }
            }
            if isOpen { return nil }
            step = (step as NSString).deletingLastPathComponent
        }
        return SandboxBackend.realResolvedPath(path)
    }

    /// What `ssh` needs besides the agent that has the keys.
    private static func publicSSH(home: String) -> [String] {
        let folder = home + "/.ssh"
        let keys = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".pub") }
        return (["config", "known_hosts"] + keys).map(folder.appendingPath)
    }

    /// Why agents cannot be allowed to change a folder, in words for the person.
    static func problem(withWritable path: String, configDir: String, in environment: AgentEnvironment) -> String? {
        var isFolder: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            return "There is no folder “\(path)”."
        }
        let folder = SandboxBackend.realResolvedPath(path)
        // A link can lead somewhere else tomorrow.
        guard folder == path else { return "“\(path)” leads to “\(folder)”. Choose that folder itself." }
        if SandboxBackend.isUnsafeContainerWorkingDirectory(folder, home: environment.home) {
            return "“\(path)” is your home folder or above it, and agents could change everything there."
        }
        let own = Agents.all.map { $0.ownFiles(in: environment) }
        let closed = secrets(home: environment.home) + [configDir] + own.flatMap { $0.protected + $0.credentials } + environment.executables.values
        guard let found = closed.flatMap(SandboxProfile.places).first(where: { isInside($0, folder) || isInside(folder, $0) }) else { return nil }
        return isInside(folder, found) ? "“\(path)” is a place that the sandbox protects."
            : "“\(path)” holds “\(found)”, which the sandbox protects."
    }

    /// Why something cannot be hidden from agents.
    /// - Parameter needed: what a certain agent does not work without.
    static func problem(withHidden path: String, needed: [String] = [], in environment: AgentEnvironment) -> String? {
        guard path.hasPrefix("/") else { return "There is no “\(path)”." }
        let place = SandboxBackend.realResolvedPath(path)
        if SandboxBackend.isUnsafeContainerWorkingDirectory(place, home: environment.home) {
            return "“\(path)” is your home folder or above it, and agents can't work without the files there."
        }
        return needed.flatMap(SandboxProfile.places).first { isInside($0, place) }
            .map { "“\(path)” is hidden from agents, but this one needs “\($0)”." }
    }

    private static func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }

    /// A status line or a hook is a program of the person's, and it can be
    /// anywhere among the agent's files. What the settings name counts as one,
    /// unless it looks like the log or the list that a hook writes.
    static func programs(in folder: String, namedIn settings: [String], except data: Set<String>) -> [String] {
        let files = FileManager.default
        let words = Set(settings.compactMap { try? String(contentsOfFile: $0, encoding: .utf8).lowercased() }.flatMap {
            $0.split { !$0.isLetter && !$0.isNumber && !"._-".contains($0) }
        })
        func isProgram(_ path: String) -> Bool {
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return false }
            return files.isExecutableFile(atPath: path) || ![
                "log", "txt", "json", "jsonl", "csv", "md", "db", "sqlite", "lock", "pid", "tmp",
            ].contains((path as NSString).pathExtension.lowercased())
        }
        func holdsProgram(_ path: String) -> Bool {
            guard let names = files.enumerator(atPath: path) else { return false }
            var seen = 0
            for case let name as String in names {
                seen += 1
                // Too many to look at them all.
                if seen > 2000 || isProgram(path.appendingPath(name)) { return true }
            }
            return false
        }
        return ((try? files.contentsOfDirectory(atPath: folder)) ?? []).filter { name in
            guard !data.contains(name), words.contains(Substring(name.lowercased())) else { return false }
            let path = folder.appendingPath(name)
            return isProgram(path) || holdsProgram(path)
        }.map(folder.appendingPath)
    }

    /// Variables that open doors the sandbox closes. Others stay: agents get
    /// their own keys that way.
    private static let dropped = [
        "SSH_AUTH_SOCK", "GH_TOKEN", "GITHUB_TOKEN", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
    ]

    /// What goes in front of an agent's command. The shell fills in the tab's
    /// own terminal, which Canopy does not know before it starts.
    /// - Parameters:
    ///   - withToken: also hands on the pipe with Claude's token.
    ///   - allowsPush: also the SSH agent, and GitHub's sign-in for `gh` and git.
    static func launcher(
        files: SandboxFiles, environment: [String: String], terminal: String = #""$(tty)""#, withToken: Bool = false, allowsPush: Bool = false
    ) -> String {
        var set = environment.merging(["TMPDIR": files.temporary]) { $1 }
        if withToken { set["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] = "7" }
        if allowsPush {
            set.merge([
                "GH_CONFIG_DIR": files.gitHub, "GIT_CONFIG_COUNT": "2",
                // The empty one ends the list of others, such as the Keychain's.
                "GIT_CONFIG_KEY_0": "credential.https://github.com.helper", "GIT_CONFIG_VALUE_0": "",
                "GIT_CONFIG_KEY_1": "credential.https://github.com.helper", "GIT_CONFIG_VALUE_1": "!gh auth git-credential",
            ]) { $1 }
        }
        let dropped = dropped.filter { !allowsPush || $0 != "SSH_AUTH_SOCK" }
        let pipe = withToken ? "7< \(SandboxBackend.shellSingleQuoted(files.token)) " : ""
        let variables = set.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(SandboxBackend.shellSingleQuoted($0.value))" }
        return (["/usr/bin/sandbox-exec \(pipe)-D TTY=\(terminal) -f", SandboxBackend.shellSingleQuoted(files.profile), "/usr/bin/env"]
            + dropped.map { "-u \($0)" } + variables).joined(separator: " ")
    }

    struct Git: Equatable {
        /// Where commits go. It may be far from the session's folder.
        var folder: String?
        /// The part of it for this folder alone.
        var own: String?
        /// A worktree's `.git` file, which says where that is.
        var pointer: String?
    }

    /// Read from the files, and with suspicion: an agent can write a `.git` in a
    /// folder that has none, and would then choose what the next session may
    /// change. A worktree counts only if its repository knows it.
    static func git(of folder: String) -> Git {
        func kind(_ path: String) -> mode_t? {
            var found = stat()
            return lstat(path, &found) == 0 ? found.st_mode & S_IFMT : nil
        }
        func line(_ path: String) -> String? {
            guard kind(path) == S_IFREG, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func resolved(_ path: String, from folder: String) -> String {
            SandboxBackend.realResolvedPath(path.hasPrefix("/") ? path : folder.appendingPath(path))
        }

        var place = SandboxBackend.realResolvedPath(folder)
        while kind(place.appendingPath(".git")) == nil {
            guard place.count > 1 else { return Git() }
            place = (place as NSString).deletingLastPathComponent
        }
        let found = place.appendingPath(".git")
        if kind(found) == S_IFDIR { return Git(folder: found, own: found) }
        guard let pointer = line(found), pointer.hasPrefix("gitdir: ") else { return Git(pointer: found) }
        let own = resolved(String(pointer.dropFirst("gitdir: ".count)), from: place)
        guard let back = line(own.appendingPath("gitdir")), resolved(back, from: own) == found,
              let common = line(own.appendingPath("commondir")).map({ resolved($0, from: own) }),
              (own as NSString).deletingLastPathComponent == common.appendingPath("worktrees") else { return Git(pointer: found) }
        return Git(folder: common, own: own, pointer: found)
    }
}
