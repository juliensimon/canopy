import Foundation

/// What a program in Canopy's sandbox may touch, and the `sandbox-exec` profile
/// that says so.
///
/// Everything is allowed first and then taken away: agents and build tools need
/// far more of macOS than anyone can list. In a profile the last rule that
/// matches wins, so the order of the rules below is part of their meaning.
/// `SandboxEscapeTests` has an attempt for each of them.
struct SandboxProfile: Equatable, Sendable {
    enum Network: Equatable, Sendable { case internet, thisMacOnly }

    /// Files and folders, with everything in them, that may be changed.
    var writable: [String] = []
    /// `~/.claude.json` here also covers its lock and its backups.
    var writablePrefixes: [String] = []
    /// Folders shared with programs outside. Weaker than `writable`.
    var temporary: [String] = []
    var temporaryExceptPrefixes: [String] = []
    /// Never changed, also when inside something writable or not there yet.
    var protected: [String] = []
    /// Neither read nor changed.
    var hidden: [String] = []
    /// Exceptions inside `hidden`, for reading only.
    var readable: [String] = []
    /// A repository's `.git` folder. It is writable only if it is in `writable`.
    /// What makes git run programs is protected in it.
    var gitFolder: String?
    /// Folders whose sockets may be connected to.
    var reachableSockets: [String] = []
    var network = Network.internet

    /// For `Process`, whose programs have no terminal.
    static func arguments(profile path: String) -> [String] { ["-D", "TTY=/dev/null", "-f", path] }

    var text: String {
        let writable = writable.map(Self.real), temporary = temporary.map(Self.real)
        let git = gitFolder.map(Self.real)
        let protected = protected.flatMap(Self.places), hidden = hidden.flatMap(Self.places)
        let devices = ["/dev/null", "/dev/zero", "/dev/dtracehelper", "/dev/tty", "/dev/ptmx"].map { Self.filter("literal", $0) }
        // Its own terminal, and terminals it opens itself. Not another tab's.
        let terminals = [#"(literal (param "TTY"))"#, ##"(require-all (regex #"^/dev/ttys[0-9]+$") (extension "com.apple.sandbox.pty"))"##]

        var rules = ["(version 1)", "(allow default)", "(deny file-write*)"]
        rules += Self.rule("allow file-write*", temporary.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-write*", temporaryExceptPrefixes.map { Self.filter("prefix", Self.real($0)) })
        rules += Self.rule(
            "allow file-write*",
            writable.map { Self.filter("subpath", $0) } + writablePrefixes.map { Self.filter("prefix", Self.real($0)) }
                + devices + terminals)
        if let git { rules += Self.gitRules(git) }
        rules += Self.rule("deny file-write*", protected.map { Self.filter("subpath", $0) })
        rules += Self.rule("deny file-read* file-write*", hidden.map { Self.filter("subpath", $0) })
        rules += Self.rule("allow file-read*", readable.flatMap(Self.places).map { Self.filter("subpath", $0) })
        // A rule names a path. Moving a folder around it, and putting another in
        // its place, would get past it.
        let fixed = Set((protected + hidden + [git].compactMap { $0 }).flatMap(Self.ancestors))
            .filter { folder in writable.contains { folder == $0 || folder.hasPrefix($0 + "/") } }
        rules += Self.rule("deny file-write-unlink", fixed.union(writable).sorted().map { Self.filter("literal", $0) })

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
        case .thisMacOnly:
            rules += [
                "(deny network*)",
                // Downloads in the background for whoever asks.
                #"(deny mach-lookup (global-name "com.apple.nsurlsessiond"))"#,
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
    /// wherever `commondir` points.
    private static func gitRules(_ git: String) -> [String] {
        let root = "^" + escaped(git), module = "(worktrees/[^/]+/)?modules/(.*/)?"
        return rule("deny file-write*", [
            filter("literal", git),
            filter("regex", "\(root)/\(anyOf(["hooks", "config", "config.worktree", "commondir"]))(/|$)"),
            filter("regex", "\(root)/worktrees/[^/]+/\(anyOf(["config.worktree"]))$"),
            filter("regex", "\(root)/\(module)\(anyOf(["hooks", "config", "config.worktree", "commondir"]))(/|$)"),
        ]) + rule("deny file-write-data file-write-unlink", [
            // Not `create`: git makes these for a new worktree.
            filter("regex", "\(root)/worktrees/[^/]+/\(anyOf(["commondir", "gitdir"]))$"),
        ]) + rule("deny file-write-unlink", [
            "(require-all (vnode-type DIRECTORY) \(filter("regex", "\(root)/worktrees(/[^/]+(/modules)?)?$")))",
            "(require-all (vnode-type DIRECTORY) \(filter("regex", "\(root)/(worktrees/[^/]+/)?modules(/.*)?$"))"
                + " (require-not \(filter("regex", "/(refs|logs|objects|rebase-merge|rebase-apply|sequencer)(/|$)"))))",
        ])
    }

    /// The disk ignores case, and folds some other letters to these.
    private static func anyOf(_ names: [String]) -> String {
        let spelled = names.map { name in
            name.map { $0.isLetter ? "[\($0.lowercased())\($0.uppercased())]" : escaped(String($0)) }.joined()
        }
        return "(" + (spelled + ["[^/]*[^ -~/][^/]*"]).joined(separator: "|") + ")"
    }

    private static func escaped(_ text: String) -> String {
        text.map { #".^$*+?()[]{}|\"#.contains($0) ? "\\\($0)" : String($0) }.joined()
    }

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

    /// The path, and where it leads if it is a link: neither may be replaced.
    private static func places(_ path: String) -> [String] {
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
