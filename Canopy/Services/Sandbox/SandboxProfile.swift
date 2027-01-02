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

    /// Files and folders, with everything in them, that may be changed.
    var writable: [String] = []
    /// `~/.claude.json` here also covers its lock and its backups.
    var writablePrefixes: [String] = []
    /// Folders that the person added. Not the repositories in them, where
    /// settings and hooks are programs that run outside later.
    var added: [String] = []
    /// Folders shared with programs outside. Weaker than `writable`: they can
    /// be moved or deleted as a whole.
    var temporary: [String] = []
    var temporaryExceptPrefixes: [String] = []
    /// Never changed, also when inside something writable or not there yet.
    var protected: [String] = []
    /// Folders like `protected`, in which something new may still be put, one or
    /// two levels down and ready-made.
    var addOnly: [String] = []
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
        let writable = writable.map(Self.real), added = added.map(Self.real), temporary = temporary.map(Self.real)
        let git = gitFolder.map(Self.real)
        let addOnly = addOnly.map(Self.real)
        let protected = (protected + self.addOnly).flatMap(Self.places), hidden = hidden.flatMap(Self.places)
        let devices = ["/dev/null", "/dev/zero", "/dev/dtracehelper", "/dev/tty", "/dev/ptmx"].map { Self.filter("literal", $0) }
        // Its own terminal, and terminals it opens itself. Not another tab's.
        let terminals = [#"(literal (param "TTY"))"#, ##"(require-all (regex #"^/dev/ttys[0-9]+$") (extension "com.apple.sandbox.pty"))"##]

        var rules = ["(version 1)", "(allow default)", "(deny file-write*)"]
        rules += Self.rule("allow file-write*", temporary.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-write*", temporaryExceptPrefixes.map { Self.filter("prefix", Self.real($0)) })
        // Before the session's own folders, which can be inside one of these.
        rules += Self.rule("allow file-write*", added.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-write*", added.map { Self.filter("regex", "^\(Self.escaped($0))/(.*/)?[^/]*\\.git(/|$)") })
        rules += Self.rule(
            "allow file-write*",
            writable.map { Self.filter("subpath", $0) } + writablePrefixes.map { Self.filter("prefix", Self.real($0)) }
                + devices + terminals)
        if let git { rules += Self.gitRules(git, own: ownGitFolder.map(Self.real)) }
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
        let fixed = Set((protected + hidden + [git].compactMap { $0 }).flatMap(Self.ancestors))
            .filter { folder in (writable + added).contains { folder == $0 || folder.hasPrefix($0 + "/") } }
        rules += Self.rule("deny file-write-unlink", fixed.union(writable + added).sorted().map { Self.filter("literal", $0) })
        // The same for one that is missing, which could be moved in ready-made.
        rules += Self.rule(
            "deny file-write-create",
            fixed.filter { !FileManager.default.fileExists(atPath: $0) }.sorted().map { Self.filter("literal", $0) })

        rules += [
            // A disk image could be put over a protected folder.
            "(deny file-mount file-unmount)",
            // Programs outside: starting them, scripting them, looking into them.
            "(deny lsopen)", "(deny appleevent-send)", "(deny job-creation)", "(deny mach-priv-task-port)",
            "(deny signal)", "(allow signal (target same-sandbox))",
            "(deny user-preference-write)",
            "(deny file-ioctl (ioctl-command TIOCSTI))",
        ]
        rules += Self.rule("deny mach-lookup", Self.services.map { Self.filter("global-name", $0) })

        let sockets = reachableSockets.map { "(remote unix-socket \(Self.filter("subpath", Self.real($0))))" }
        switch network {
        case .internet:
            rules.append("(deny network-outbound (remote unix-socket))")
            rules += Self.rule("allow network-outbound", [Self.filter("literal", "/private/var/run/mDNSResponder")] + sockets)
        case .thisMacOnly, .none:
            // The second one downloads in the background for whoever asks.
            rules += ["(deny network*)", #"(deny mach-lookup (global-name "com.apple.nsurlsessiond"))"#]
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

    /// Services that act outside for whoever asks.
    private static let services = [
        "com.apple.coreservices.launchservicesd", "com.apple.lsd.modifydb", "com.apple.coreservices.appleevents",
        "com.apple.siri.VoiceShortcuts.xpc", "com.apple.DiskArbitration.diskarbitrationd",
        "com.apple.SecurityServer", "com.apple.securityd", "com.apple.securityd.xpc", "com.apple.pasteboard.1",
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
        return rule("deny file-write*", [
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
