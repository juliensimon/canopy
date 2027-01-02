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
            ".ssh", ".aws", ".azure", ".config/gcloud", ".kube", ".docker/config.json", ".docker/contexts", ".gnupg", ".netrc",
            ".vault-token", ".password-store", ".config/sops", ".config/rclone", ".huggingface/token",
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

    /// For what Canopy itself puts in the person's temporary folder for a moment.
    /// Agents can write everywhere else in it.
    static func ownTemporary(_ name: String) -> String { (userTemporary() ?? "/private/tmp") + "/canopy-own-" + name }

    private static func userTemporary() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0, let resolved = realpath(buffer, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Apple's library and `mktemp` ignore `TMPDIR`, so the shared folders stay
    /// writable. Except what programs outside run or trust from there:
    /// `xcrun_db` decides which compiler and git the whole Mac uses.
    static func temporary() -> (writable: [String], exceptPrefixes: [String]) {
        var writable = ["/private/tmp", "/private/var/tmp"]
        var except = [
            "/private/tmp/canopy-", "/private/tmp/claude-", "/private/tmp/tmux-", "/private/tmp/ssh-", "/private/tmp/com.apple.launchd.",
        ]
        if let folder = userTemporary() {
            writable.append(folder)
            except += [folder + "/xcrun_db", folder + "/canopy-own-"]
        }
        return (writable, except)
    }
}

// MARK: - One session

extension SandboxRules {
    /// What an agent in a folder may touch.
    static func profile(
        agent: any AgentAdapter, folder: String, files: SandboxFiles, configDir: String,
        added: SandboxAdditions = SandboxAdditions(), repositories: [String]? = nil, sshSocket: String? = nil, in environment: AgentEnvironment
    ) -> SandboxProfile {
        let own = agent.ownFiles(in: environment), shared = temporary()
        var git = git(of: folder), closed: [String] = []
        // Found through a link that was put there just now.
        if let found = git.pointer ?? git.folder, !isInside(folder, (found as NSString).deletingLastPathComponent) { git = Git() }
        if ![git.folder, git.pointer].contains(folder.appendingPath(".git")) {
            // Git looks there first, also in a bare repository.
            closed = [folder.appendingPath(".git")]
            if let missing = missingForARepository(in: folder) {
                closed += missing
            } else {
                git = Git(folder: folder, own: folder)
            }
        }
        let others = Agents.all.filter { $0.kind != agent.kind }.flatMap { $0.ownFiles(in: environment).credentials }
        let servers = Agents.all.flatMap { $0.ownFiles(in: environment).servers }
        // In parts: older compilers give up on the whole.
        var writable = [files.temporary] + own.state + caches(home: environment.home)
        if let repository = git.folder { writable.append(repository) }
        var protected = own.protected + closed
        for state in own.state { protected += programs(in: state, namedIn: own.protected, except: own.data) }
        if let pointer = git.pointer { protected.append(pointer) }
        for worktree in worktrees(of: git, inside: folder) { protected.append(worktree.appendingPath(".git")) }
        var hidden = secrets(home: environment.home) + [configDir] + others
        hidden += servers + added.hidden
        var profile = SandboxProfile(
            folder: folder, writable: writable,
            writablePrefixes: own.statePrefixes, added: added.writable, addedRepositories: repositories,
            temporary: shared.writable, temporaryExceptPrefixes: shared.exceptPrefixes,
            protected: protected,
            addOnly: own.addOnly, worktrees: own.worktrees,
            perProject: agent.perProject(
                folder: folder, repository: git.folder.flatMap { $0.hasSuffix("/.git") ? ($0 as NSString).deletingLastPathComponent : nil },
                in: environment),
            hidden: hidden,
            readable: added.allowsPush ? [files.gitHub] + publicSSH(home: environment.home) : [],
            gitFolder: git.folder, ownGitFolder: git.own,
            reachableSockets: [files.temporary])
        if let socket = sshSocket.flatMap({ Self.sshSocket($0, outside: profile) }) { profile.reachableSockets.append(socket) }
        return profile
    }

    /// The socket of the person's SSH agent, unless an agent could put a link to
    /// another program's in its place. Every link on the way counts.
    static func sshSocket(_ path: String, outside profile: SandboxProfile) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var open = profile.writable + profile.added + profile.temporary
        if let folder = profile.folder { open.append(folder) }
        open = open.map(SandboxBackend.realResolvedPath)
        var found = "", rest = path.split(separator: "/").map(String.init), links = 0
        while !rest.isEmpty {
            let name = rest.removeFirst()
            if name == "." { continue }
            if name == ".." { found = (found as NSString).deletingLastPathComponent; continue }
            let next = (found == "/" ? "" : found) + "/" + name
            let canChange = open.contains { next != $0 && isInside(next, $0) }
                && !profile.temporaryExceptPrefixes.contains { next.hasPrefix($0) }
            if canChange { return nil }
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                links += 1
                guard links < 32 else { return nil }
                if target.hasPrefix("/") { found = "" }
                rest = target.split(separator: "/").map(String.init) + rest
            } else {
                found = next
            }
        }
        return found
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
        var closed = secrets(home: environment.home) + [configDir] + Array(environment.executables.values)
        for files in own { closed += [files.protected, files.addOnly, files.credentials, files.servers].joined() }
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

    /// What Canopy's own git may not read. A closed folder can still be where
    /// the person has this repository.
    static func hiddenFromGit(home: String, added: [String], needed: [String]) -> [String] {
        let needed = needed.flatMap(SandboxProfile.places)
        return (secrets(home: home) + added).filter { path in
            !SandboxProfile.places(path).contains { place in needed.contains { isInside($0, place) } }
        }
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
    static let dropped = [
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

    /// The worktrees inside a folder, which are often in the repository's own.
    /// Git on the Mac obeys the `.git` file in each. Without the folder itself.
    /// An agent can write an entry, so the folder has to agree, and none is in
    /// the repository's `.git`.
    static func worktrees(of git: Git, inside folder: String) -> [String] {
        guard let repository = git.folder else { return [] }
        let all = repository.appendingPath("worktrees"), folder = SandboxBackend.realResolvedPath(folder)
        return ((try? FileManager.default.contentsOfDirectory(atPath: all)) ?? []).compactMap { name in
            let part = all.appendingPath(name)
            guard let pointer = line(part.appendingPath("gitdir")) else { return nil }
            let place = resolved((pointer as NSString).deletingLastPathComponent, from: part)
            guard place != folder, isInside(place, folder), !isInside(place, repository) else { return nil }
            return Self.git(of: place) == Git(folder: repository, own: part, pointer: place.appendingPath(".git")) ? place : nil
        }.sorted()
    }

    /// Every repository in some folders: its `.git`, or the folder itself if it
    /// is a bare one. Nil if there is too much to search or to read it all.
    static func repositories(in folders: [String], limit: Int = 100_000) -> [String]? {
        guard !folders.isEmpty else { return [] }
        var paths: [UnsafeMutablePointer<CChar>?] = folders.map { strdup(SandboxBackend.realResolvedPath($0)) } + [nil]
        defer { paths.forEach { free($0) } }
        guard let search = fts_open(&paths, FTS_PHYSICAL | FTS_NOSTAT | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(search) }
        var found: [String] = [], count = 0
        while let entry = fts_read(search) {
            let info = Int32(entry.pointee.fts_info)
            if [FTS_DNR, FTS_ERR, FTS_NS].contains(info) { return nil }
            if info == FTS_DP { continue }
            count += 1
            guard count <= limit else { return nil }
            let path = String(cString: entry.pointee.fts_path), name = (path as NSString).lastPathComponent.lowercased()
            if name.hasSuffix(".git") {
                found.append(path)
                fts_set(search, entry, FTS_SKIP)
            } else if name == "head" {
                let folder = (path as NSString).deletingLastPathComponent
                if missingForARepository(in: folder) == nil { found.append(folder) }
            }
        }
        return found
    }

    /// Git also takes a folder itself for a repository, if it has a `HEAD`, and
    /// `objects` and `refs` or a `commondir` that says where those are. An agent
    /// must not make one out of its folder: the person's prompt asks git about it
    /// at once. Nil if it is one.
    private static func missingForARepository(in folder: String) -> [String]? {
        func isMissing(_ name: String) -> Bool { kind(folder.appendingPath(name)) == nil }
        if isMissing("HEAD") { return [folder.appendingPath("HEAD")] }
        let missing = ["commondir"] + ["refs", "objects"].filter(isMissing).prefix(1)
        return missing.count == 1 ? nil : missing.map(folder.appendingPath)
    }

    private static func kind(_ path: String) -> mode_t? {
        var found = stat()
        return lstat(path, &found) == 0 ? found.st_mode & S_IFMT : nil
    }

    private static func line(_ path: String) -> String? {
        guard kind(path) == S_IFREG, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resolved(_ path: String, from folder: String) -> String {
        SandboxBackend.realResolvedPath(path.hasPrefix("/") ? path : folder.appendingPath(path))
    }
}
