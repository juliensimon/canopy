import Foundation

/// What a program in Canopy's sandbox may touch, and the `sandbox-exec` profile
/// that says so.
///
/// Everything is allowed first and then taken away: agents and build tools need
/// far more of macOS than anyone can list. In a profile the last rule that
/// matches wins, so the order of the rules below is part of their meaning.
/// `SandboxEscapeTests` has an attempt for each of them.
struct SandboxProfile: Equatable, Sendable {
    enum Network: Equatable, Sendable { case internet, thisMacOnly, none }

    /// The session's own folder, where it was when the person opened it. The
    /// rules take this name as it is, and the repository's in it: who puts a
    /// link there opens nothing.
    var folder: String?
    /// Files and folders, with everything in them, that may be changed.
    var writable: [String] = []
    /// `~/.claude.json` here also covers its lock and its backups.
    var writablePrefixes: [String] = []
    /// Folders that the person added. Not the repositories in them, where
    /// settings and hooks are programs that run outside later.
    var added: [String] = []
    /// The repositories in `added`. Nil if nobody knows: then no folder there
    /// can be moved or deleted, because one can be in it.
    var addedRepositories: [String]?
    /// Folders shared with programs outside. Weaker than `writable`: they can
    /// be moved or deleted as a whole.
    var temporary: [String] = []
    var temporaryExceptPrefixes: [String] = []
    /// Never changed, also when inside something writable or not there yet.
    var protected: [String] = []
    /// Folders like `protected`, in which something new may still be put, one or
    /// two levels down and ready-made.
    var addOnly: [String] = []
    /// Folders in which an agent makes worktrees, two levels down. The `.git`
    /// files in them come new, and then stay as they are.
    var worktrees: [String] = []
    /// A folder where an agent keeps something for every project, and the parts
    /// of it that may be changed: whole folders, and all that starts like this.
    struct PerProject: Equatable, Sendable {
        var folder: String
        var own: [String]
        var ownPrefixes: [String]
    }
    var perProject: PerProject?
    /// Neither read nor changed.
    var hidden: [String] = []
    /// Exceptions inside `hidden`, for reading only.
    var readable: [String] = []
    /// A repository's `.git` folder. It is writable only if it is in `writable`.
    /// What makes git run programs is protected in it.
    var gitFolder: String?
    /// The part of it that belongs to this session: for a worktree its private
    /// folder, otherwise all of it.
    var ownGitFolder: String?
    /// Sockets, or folders with them, that may be connected to.
    var reachableSockets: [String] = []
    var network = Network.internet

    /// For `Process`, whose programs have no terminal.
    static func arguments(profile path: String) -> [String] { ["-D", "TTY=/dev/null", "-f", path] }
    static func arguments(text: String) -> [String] { ["-D", "TTY=/dev/null", "-p", text] }

    var text: String {
        func isInFolder(_ path: String) -> Bool { folder.map { path == $0 || path.hasPrefix($0 + "/") } == true }
        func place(_ path: String) -> String { isInFolder(path) ? path : Self.real(path) }
        func places(_ path: String) -> [String] { (isInFolder(path) ? [path] : []) + Self.places(path) }
        let writable = ([folder].compactMap { $0 } + writable).map(place), added = added.map(Self.real), temporary = temporary.map(Self.real)
        let git = gitFolder.map(place)
        let addOnly = addOnly.map(Self.real)
        let protected = (protected + self.addOnly).flatMap(places), hidden = hidden.flatMap(places)
        let devices = ["/dev/null", "/dev/zero", "/dev/dtracehelper", "/dev/tty", "/dev/ptmx"].map { Self.filter("literal", $0) }
        // Its own terminal, and terminals it opens itself. Not another tab's:
        // someone types there.
        let terminals = [#"(literal (param "TTY"))"#, ##"(require-all (regex #"^/dev/ttys[0-9]+$") (extension "com.apple.sandbox.pty"))"##]

        var rules = ["(version 1)", "(allow default)", "(deny file-write*)"]
        rules.append(##"(deny file-read* file-ioctl (regex #"^/dev/ttys[0-9]+$"))"##)
        rules += Self.rule("allow file-read* file-ioctl", terminals)
        rules += Self.rule("allow file-write*", temporary.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-write*", temporaryExceptPrefixes.map { Self.filter("prefix", Self.real($0)) })
        // Before the session's own folders, which can be inside one of these.
        rules += Self.rule("allow file-write*", added.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-write*", added.map { Self.filter("regex", "^\(Self.escaped($0))/(.*/)?[^/]*\\.git(/|$)") })
        let repositories = (addedRepositories ?? []).flatMap(Self.places)
        rules += Self.rule("deny file-write*", repositories.map { Self.filter("subpath", $0) })
        if addedRepositories == nil {
            rules += Self.rule("deny file-write-unlink", added.map { "(require-all (vnode-type DIRECTORY) \(Self.filter("subpath", $0)))" })
        }
        let own = writable.map { Self.filter("subpath", $0) }, prefixes = writablePrefixes.map { Self.filter("prefix", Self.real($0)) }
        rules += Self.rule("allow file-write*", own + prefixes + devices + terminals)
        if let git { rules += Self.gitRules(git, own: ownGitFolder.map(place)) }
        for folder in worktrees.map({ Self.escaped(Self.real($0)) }) {
            let pointers = [Self.filter("regex", "^\(folder)/(.*/)?\\.git$")]
            rules += Self.rule("deny file-write*", pointers) + Self.rule("allow file-write-create", pointers)
            rules += Self.rule("deny file-write-unlink", ["(require-all (vnode-type DIRECTORY) \(Self.filter("regex", "^\(folder)(/[^/]+)?(/[^/]+)?$")))"])
        }
        if let perProject {
            // By name, not where they lead: an agent can put a link there, and
            // the next start would open what it leads to.
            let base = Self.real(perProject.folder)
            func part(_ path: String) -> String { base + path.dropFirst(perProject.folder.count) }
            let own = perProject.own.map(part), around = own.map { ($0 as NSString).deletingLastPathComponent }
            rules += Self.rule("deny file-write*", [Self.filter("regex", "^\(Self.escaped(base))/")])
            rules += Self.rule(
                "allow file-write*",
                own.map { Self.filter("subpath", $0) } + perProject.ownPrefixes.map { Self.filter("prefix", part($0)) })
            // The folder around a part, which can be missing.
            rules += Self.rule("allow file-write-create", around.map { Self.filter("literal", $0) })
        }
        rules += Self.rule("deny file-write*", protected.map { Self.filter("subpath", $0) })
        rules += Self.rule("allow file-write-create", addOnly.map { Self.filter("regex", "^\(Self.escaped($0))/[^/]+(/[^/]+)?$") })
        // Vibe makes the folders of a new copy read-only once it is in place.
        rules += Self.rule("allow file-write-mode", addOnly.map {
            "(require-all (vnode-type DIRECTORY) \(Self.filter("regex", "^\(Self.escaped($0))/[^/]+/[^/]+(/|$)")))"
        })
        rules += Self.rule("deny file-write-mode", addOnly.flatMap(Self.copies).map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-read* file-write*", hidden.map { Self.filter("subpath", $0) })
        rules += Self.rule("allow file-read*", readable.flatMap(Self.places).map { Self.filter("subpath", $0) })
        // A rule names a path. Moving a folder around it, and putting another in
        // its place, would get past it.
        var closed = protected + hidden + repositories.filter { !isInFolder($0) }
        if let git { closed.append(git) }
        var around = Set(closed.flatMap(Self.ancestors))
        if let perProject { around.insert(Self.real(perProject.folder)) }
        let open = writable + added
        let fixed = around.filter { folder in open.contains { folder == $0 || folder.hasPrefix($0 + "/") } }
        rules += Self.rule("deny file-write-unlink", fixed.union(open).sorted().map { Self.filter("literal", $0) })
        // The same for one that is missing, which could be moved in ready-made.
        rules += Self.rule(
            "deny file-write-create",
            fixed.filter { !FileManager.default.fileExists(atPath: $0) }.sorted().map { Self.filter("literal", $0) })
        // The next start opens what these lead to. So none may become a link,
        // nor a folder on the way: a cache that is missing could be made as one.
        let resolved = worktrees + (perProject?.own ?? [])
        let opened = open + temporary + resolved.map(Self.real)
        let links = Set(opened + opened.flatMap(Self.ancestors)).sorted().map { Self.filter("literal", $0) }
            + prefixes
        rules += Self.rule("deny file-write-create", links.map { "(require-all (vnode-type SYMLINK) \($0))" })

        rules += [
            // A disk image could be put over a protected folder.
            "(deny file-mount file-unmount)",
            // Programs outside: starting them, scripting them, looking into them.
            "(deny lsopen)", "(deny appleevent-send)", "(deny job-creation)", "(deny mach-priv-task-port)",
            "(deny signal)", "(allow signal (target same-sandbox))",
            "(deny user-preference-write)",
            "(deny file-ioctl (ioctl-command TIOCSTI))",
        ]
        // All the others are programs outside, or start them: Apple's containers,
        // the iOS Simulator, the Keychain, and what anyone may install tomorrow.
        rules.append("(deny mach-lookup)")
        rules += Self.rule("allow mach-lookup", (Self.services + (network == .internet ? Self.internetServices : [])).map {
            Self.filter("global-name", $0)
        } + [
            #"(xpc-service-name "com.apple.MTLCompilerService")"#,
            // The parts of a browser find each other like this. It answers only
            // the programs that it started itself. Careful: a class that ends
            // with `-` makes this filter match every name there is.
            ##"(global-name-regex #"^.*\.MachPortRendezvousServer\.[0-9]+$")"##,
        ])

        let sockets = ([folder].compactMap { $0 } + reachableSockets.map(Self.real)).map { "(remote unix-socket \(Self.filter("subpath", $0)))" }
        switch network {
        case .internet:
            rules.append("(deny network-outbound (remote unix-socket))")
            rules += Self.rule("allow network-outbound", [Self.filter("literal", "/private/var/run/mDNSResponder")] + sockets)
        case .thisMacOnly, .none:
            rules.append("(deny network*)")
        }
        if network == .thisMacOnly {
            rules += [
                #"(allow network-bind (local ip "localhost:*") (local unix-socket))"#,
                #"(allow network-inbound (local ip "localhost:*") (local unix-socket))"#,
            ]
            rules += Self.rule("allow network-outbound", [#"(remote ip "localhost:*")"#] + sockets)
        }
        return rules.joined(separator: "\n") + "\n"
    }

    /// The services of macOS that programs in the sandbox may talk to: who the
    /// users are, where the temporary folder is, settings, fonts, logs, what
    /// changed in a folder, which app opens what, and staying awake.
    private static let services = [
        "com.apple.system.opendirectoryd.libinfo", "com.apple.system.opendirectoryd.membership", "com.apple.bsd.dirhelper",
        "com.apple.cfprefsd.agent", "com.apple.cfprefsd.daemon", "com.apple.fonts", "com.apple.FontObjectsServer",
        "com.apple.logd", "com.apple.system.logger", "com.apple.system.notification_center", "com.apple.FSEvents",
        "com.apple.lsd.mapdb", "com.apple.PowerManagement.control",
        "com.apple.SystemConfiguration.configd", "com.apple.SystemConfiguration.DNSConfiguration",
    ]
    /// These reach the internet themselves: names, and checks of certificates.
    private static let internetServices = [
        "com.apple.dnssd.service", "com.apple.trustd", "com.apple.trustd.agent", "com.apple.TrustEvaluationAgent",
    ]

    /// Git runs programs named in its settings and hooks, and reads both from
    /// wherever `commondir` points. A stopped rebase also has a list of commands.
    /// The disk ignores case, and so do these patterns.
    private static func gitRules(_ git: String, own: String?) -> [String] {
        let root = "^" + escaped(git), worktree = "(worktrees/[^/]+/)?"
        let running = ["rebase-merge", "rebase-apply", "sequencer"]
        // What changes in a submodule by working in it. Not the rest: a folder
        // could be moved in with settings in it.
        let working = running + [
            "objects", "refs", "logs", "lfs", "index", "packed-refs", "shallow", "gc.pid", "gc.log", "HEAD", "ORIG_HEAD",
            "FETCH_HEAD", "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE", "CHERRY_PICK_HEAD", "REVERT_HEAD",
            "REBASE_HEAD", "COMMIT_EDITMSG", "SQUASH_MSG", "BISECT_LOG", "BISECT_START", "BISECT_TERMS", "BISECT_NAMES",
        ]
        var rules = rule("deny file-write*", [
            filter("literal", git),
            filter("regex", "\(root)/\(worktree)modules(/|$)"),
            filter("regex", "\(root)/\(worktree)\(anyOf(running, orFoldedLetters: false))(/|$)"),
        ]) + rule("allow file-write*", [
            filter("regex", "\(root)/\(worktree)modules/(.*/)?\(anyOf(working, orFoldedLetters: false))(\\.lock|\\.new)?(/|$)"),
        ] + running.compactMap { name in own.map { filter("subpath", $0.appendingPath(name)) } })
        + rule("deny file-write*", [
            filter("regex", "\(root)/\(anyOf(["hooks", "config", "config.worktree", "commondir"]))(/|$)"),
            filter("regex", "\(root)/worktrees/[^/]+/\(anyOf(["config.worktree"]))$"),
            filter("regex", "\(root)/\(worktree)modules/(.*/)?\(anyOf(["hooks", "config", "config.worktree", "commondir"], orFoldedLetters: false))(/|$)"),
        ]) + rule("deny file-write-data file-write-unlink", [
            // Not `create`: git makes these for a new worktree.
            filter("regex", "\(root)/worktrees/[^/]+/\(anyOf(["commondir", "gitdir"]))$"),
        ]) + rule("deny file-write-unlink", [
            "(require-all (vnode-type DIRECTORY) \(filter("regex", "\(root)/worktrees(/[^/]+)?$")))",
        ])
        // What the other folders of the repository are on, where the person or
        // another session works. Git's own cleaning up locks them all.
        let worktrees = git.appendingPath("worktrees")
        // If it can't be read, nobody can say which ones are there.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: worktrees))?.sorted()
        let others: [String] = names.map { $0.map { worktrees + "/" + $0 }.filter { $0 != own } }
            ?? (FileManager.default.fileExists(atPath: worktrees) ? [worktrees] : [])
        rules += rule("deny file-write*", others.map { filter("subpath", $0) })
        rules += rule("allow file-write*", others.map { filter("regex", "^\(escaped($0))/(HEAD\\.lock|logs(/HEAD(\\.lock)?)?)$") })
        if let own, own != git {
            let info = git.appendingPath("info")
            rules += rule("deny file-write*", [
                filter("regex", "\(root)/([^/]*HEAD|(shared)?index[^/]*|MERGE_[^/]*|AUTO_MERGE|SQUASH_MSG|COMMIT_EDITMSG|BISECT_[^/]*)$"),
                filter("regex", "\(root)/info/\(anyOf(["attributes", "exclude", "sparse-checkout", "grafts"]))(\\.lock)?$"),
            ])
            // Nor moved away and back, or in if it is missing.
            rules += rule("deny file-write-unlink", [filter("literal", info)])
            if !FileManager.default.fileExists(atPath: info) { rules += rule("deny file-write-create", [filter("literal", info)]) }
        }
        return rules
    }

    /// - Parameter orFoldedLetters: also every name with other than plain
    ///   letters. The disk takes some of those for these: `ſ` for `s`.
    private static func anyOf(_ names: [String], orFoldedLetters: Bool = true) -> String {
        "(" + (names.map(escaped) + (orFoldedLetters ? ["[^/]*[^ -~/][^/]*"] : [])).joined(separator: "|") + ")"
    }

    private static func escaped(_ text: String) -> String {
        text.map { #".^$*+?()[]{}|\"#.contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    /// A folder as `text` names it.
    static func subpath(_ path: String) -> String { filter("subpath", path) }

    private static func filter(_ kind: String, _ value: String) -> String {
        "(\(kind) \"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\")"
    }

    /// Nothing without filters: that would be about everything.
    private static func rule(_ operation: String, _ filters: [String]) -> [String] {
        filters.isEmpty ? [] : ["(\(operation)\n  \(filters.joined(separator: "\n  ")))"]
    }

    /// The path macOS checks. What does not exist yet keeps its name.
    private static func real(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != path else { return path }
        return (real(parent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    /// The folders two levels down that are there already.
    private static func copies(in folder: String) -> [String] {
        func names(_ path: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: path))?.sorted() ?? [] }
        return names(folder).flatMap { first in names(folder + "/" + first).map { "\(folder)/\(first)/\($0)" } }.filter {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) && isFolder.boolValue
        }
    }

    /// The path, and where it leads if it is a link: neither may be replaced.
    static func places(_ path: String) -> [String] {
        let parent = (path as NSString).deletingLastPathComponent
        let link = (real(parent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        let target = real(path)
        return link == target ? [link] : [link, target]
    }

    private static func ancestors(_ path: String) -> [String] {
        var found: [String] = [], folder = (path as NSString).deletingLastPathComponent
        while folder.count > 1 {
            found.append(folder)
            folder = (folder as NSString).deletingLastPathComponent
        }
        return found
    }
}
