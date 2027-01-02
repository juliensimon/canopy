import Foundation

/// What an Apple container gets of this Mac, besides the session's folder.
///
/// Claude has a folder of its own in there, and only parts of the person's are
/// put into it. So a file this list doesn't know stays out of the Mac's. In a
/// repository it is the other way round where git allows it: everything is
/// read-only, except what a commit changes.
struct ContainerMounts {
    struct Mount: Equatable {
        /// Paths of this Mac, without links.
        var source: String
        var target: String
        var isReadOnly = false

        /// For the shell, as one word.
        var argument: String {
            "--volume " + SandboxBackend.shellSingleQuoted("\(source):\(target)" + (isReadOnly ? ":ro" : ""))
        }
    }

    struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    private(set) var mounts: [Mount] = []
    /// The session's own folder, where no sandboxed program can write.
    private let copies: String
    private let files = FileManager.default

    /// Also makes what has to be there for it.
    /// - Parameters:
    ///   - repositories: mounted too, because a worktree's commits go there.
    ///   - own: what containers keep from one start to the next.
    init(folder: String, repositories: [String], environment: AgentEnvironment, own: String, copies: String) throws {
        self.copies = copies
        try makeFolder(copies)
        let git = SandboxRules.git(of: folder), roots = ([folder] + repositories).map(SandboxBackend.realResolvedPath)
        guard roots[0] == folder else {
            throw Refusal(errorDescription: "\(folder) leads somewhere else now. Close the tab and open the folder again.")
        }
        for root in roots {
            add(root, at: root)
            try addGit(in: root, own: git.own)
        }
        for root in roots { addWorktrees(of: git, inside: root, except: roots) }
        try addClaude(environment, own: own)
        // A folder after the one it is in.
        mounts.sort { $0.target < $1.target }
        if let path = mounts.flatMap({ [$0.source, $0.target] }).first(where: { $0.contains(":") }) {
            throw Refusal(errorDescription: "\(path) has a colon in its name, and a container can't be given such a path. Rename it, or use another sandbox.")
        }
    }

    // MARK: - Claude

    private mutating func addClaude(_ environment: AgentEnvironment, own: String) throws {
        let theirs = environment.folder(.claude), home = environment.home
        let folder = own.appendingPath("claude"), account = own.appendingPath("claude.json")
        try makeFolder(folder)
        // Once: in a container Claude signs in by itself, and the list of folders
        // it may trust is its own too.
        try copy(theirs.appendingPath(".credentials.json"), to: folder.appendingPath(".credentials.json"))
        try copy(home.appendingPath(".claude.json"), to: account)
        if kind(account) == nil { try write("{}", to: account) }
        mounts.append(Mount(source: folder, target: "/root/.claude"))
        mounts.append(Mount(source: account, target: "/root/.claude.json"))

        // Canopy shows and resumes its conversations, so they are on the Mac.
        for name in ["projects", "sessions"] { try makeFolder(theirs.appendingPath(name)) }
        for name in ["projects", "sessions", "todos", "tasks", "plans", "file-history"] where files.fileExists(atPath: theirs.appendingPath(name)) {
            add(theirs.appendingPath(name), at: "/root/.claude/" + name)
        }
        let settings = ["settings.json", "settings.local.json"]
        let known = settings + ["hooks", "plugins", "commands", "agents", "skills", "output-styles", "rules", "workflows"]
        let texts = ((try? files.contentsOfDirectory(atPath: theirs)) ?? []).filter { $0.hasSuffix(".md") }
        let programs = SandboxRules.programs(
            in: theirs, namedIn: settings.map(theirs.appendingPath), except: ClaudeAdapter().ownFiles(in: environment).data
        ).map { ($0 as NSString).lastPathComponent }
        for name in Set(known + texts + programs).sorted() where files.fileExists(atPath: theirs.appendingPath(name)) {
            add(theirs.appendingPath(name), at: "/root/.claude/" + name, readOnly: true)
        }
        // With write access an agent could give git a program to run.
        if files.fileExists(atPath: home.appendingPath(".gitconfig")) {
            add(home.appendingPath(".gitconfig"), at: "/root/.gitconfig", readOnly: true)
        }
    }

    // MARK: - Git

    /// Closes what makes git on the Mac run programs: its settings, its hooks,
    /// and the files that say where those are. A folder that could be moved away
    /// is a mount too, which holds it in place.
    /// - Parameter own: the part of a repository that is for the session's folder.
    private mutating func addGit(in root: String, own: String?) throws {
        let git = root.appendingPath(".git")
        switch kind(git) {
        case nil: return
        // A worktree's or a submodule's, which says where the repository is.
        case S_IFREG: return try addCopy(of: git)
        default: try refuseLink(git)
        }
        if let own, own.hasPrefix(git + "/") {
            add(git, at: git, readOnly: true)
            try makeFolder(git.appendingPath("logs"))
            for name in ["objects", "refs", "logs", "lfs", "rr-cache"] where kind(git.appendingPath(name)) != nil {
                try refuseLink(git.appendingPath(name))
                add(git.appendingPath(name), at: git.appendingPath(name))
            }
            add(own, at: own)
            for name in ["commondir", "gitdir"] { try addCopy(of: own.appendingPath(name)) }
            try addWorktreeSettings(in: own, of: git)
        } else {
            // Here git replaces files in the folder itself, so it stays open.
            add(git, at: git)
            try addCopy(of: git.appendingPath("config"))
            try addWorktreeSettings(in: git, of: git)
            let hooks = git.appendingPath("hooks"), worktrees = git.appendingPath("worktrees")
            if kind(hooks) == nil { try files.createDirectory(atPath: hooks, withIntermediateDirectories: false) }
            try refuseLink(hooks)
            add(hooks, at: hooks, readOnly: true)
            guard kind(worktrees) != nil else { return }
            try refuseLink(worktrees)
            add(worktrees, at: worktrees)
            // Those of other tabs.
            for name in try files.contentsOfDirectory(atPath: worktrees) where kind(worktrees.appendingPath(name)) == S_IFDIR {
                add(worktrees.appendingPath(name), at: worktrees.appendingPath(name), readOnly: true)
            }
        }
    }

    /// Other tabs' worktrees, if they are inside a folder that is mounted. The
    /// folders in between are held in place like those of the repository.
    private mutating func addWorktrees(of git: SandboxRules.Git, inside root: String, except roots: [String]) {
        let worktrees = SandboxRules.worktrees(of: git, inside: root), others = worktrees.filter { !roots.contains($0) }
        for other in others { add(other, at: other, readOnly: true) }
        /// Of the mounts around a folder, the innermost counts.
        func isClosed(_ folder: String) -> Bool {
            mounts.filter { folder == $0.target || folder.hasPrefix($0.target + "/") }.max { $0.target.count < $1.target.count }?.isReadOnly ?? true
        }
        for worktree in worktrees {
            var folder = (worktree as NSString).deletingLastPathComponent
            while folder.hasPrefix(root + "/") {
                if !isClosed(folder) { add(folder, at: folder) }
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
    }

    /// Git reads this one only if the repository says so. Then it must not be
    /// missing either.
    private mutating func addWorktreeSettings(in folder: String, of git: String) throws {
        let path = folder.appendingPath("config.worktree")
        if kind(path) == nil {
            let settings = (try? String(contentsOfFile: git.appendingPath("config"), encoding: .utf8)) ?? ""
            guard settings.lowercased().contains("worktreeconfig") else { return }
            try Data().write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        try addCopy(of: path)
    }

    // MARK: - Steps

    private mutating func add(_ path: String, at target: String, readOnly: Bool = false) {
        guard !mounts.contains(where: { $0.target == target }) else { return }
        mounts.append(Mount(source: SandboxBackend.realResolvedPath(path), target: target, isReadOnly: readOnly))
    }

    /// Read-only, for a file in a folder that is mounted itself. Mounting the
    /// file there would take away the folder's connection, without an error.
    private mutating func addCopy(of path: String) throws {
        guard kind(path) != nil else { return }
        try refuseLink(path)
        let copy = copies.appendingPath("mount-\(mounts.count)")
        try write(Data(contentsOf: URL(fileURLWithPath: path)), to: copy)
        mounts.append(Mount(source: copy, target: path, isReadOnly: true))
    }

    /// Nothing can be mounted over a link, and an agent could replace it.
    private func refuseLink(_ path: String) throws {
        guard kind(path) == S_IFLNK else { return }
        throw Refusal(errorDescription: "\(path) is a link, which a container could point somewhere else. Put the file or folder itself there, or use another sandbox.")
    }

    private func kind(_ path: String) -> mode_t? {
        var found = stat()
        return lstat(path, &found) == 0 ? found.st_mode & S_IFMT : nil
    }

    private func makeFolder(_ path: String) throws {
        try files.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func write(_ text: String, to path: String) throws { try write(Data(text.utf8), to: path) }

    private func write(_ data: Data, to path: String) throws {
        guard files.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func copy(_ path: String, to copy: String) throws {
        guard files.fileExists(atPath: path), kind(copy) == nil else { return }
        try write(Data(contentsOf: URL(fileURLWithPath: path)), to: copy)
    }
}
