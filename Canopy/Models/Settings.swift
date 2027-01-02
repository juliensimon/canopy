import CryptoKit
import Foundation

/// How Claude Code sessions are isolated from the host system.
enum SandboxBackend: String, Codable {
    /// No isolation -- claude runs directly on the host.
    case off
    /// The whole agent, any of the five, in a macOS sandbox with a profile that
    /// Canopy writes. See `SandboxProfile`.
    case canopy
    /// Docker Sandboxes microVM (`sbx run`). Requires Docker Desktop.
    case dockerSbx
    /// Apple's `container` runtime -- one lightweight VM per container.
    /// Requires macOS 26+ on Apple silicon.
    case appleContainer
    /// Claude Code's own Bash sandbox, built on macOS Seatbelt. Nothing to
    /// install, no image, no daemon.
    ///
    /// Weaker than a microVM and deliberately so: only Bash is sandboxed
    /// (Read/Edit/Write go through the permission system instead), reads
    /// default to the whole machine including ~/.ssh and ~/.aws/credentials,
    /// and it shares the kernel, user session and TCC context. Upstream is
    /// explicit that it "reduces risk but is not a complete isolation
    /// boundary", so `.appleContainer` remains the paranoid option.
    case claudeNative

    /// The `--settings` payload enabling Claude Code's own Bash sandbox.
    ///
    /// `allowUnsandboxedCommands` is explicitly false because the CLI defaults
    /// it to TRUE: with `enabled` alone, the model may retry any blocked
    /// command via `dangerouslyDisableSandbox`, and Canopy's default
    /// `--permission-mode auto` auto-approves that retry. Observed end to end:
    /// a `touch ~/probe.txt` denied by the sandbox succeeded immediately on
    /// the unsandboxed retry, so the picker was promising isolation it did not
    /// deliver.
    ///
    /// This is a different thing from inventing an allowlist. `allowedDomains`
    /// and `excludedCommands` are user preferences and are deliberately left
    /// to merge from the user's own settings; this key is the difference
    /// between "sandboxed" and "sandboxed unless the agent asks nicely", and
    /// the user picked a sandbox.
    ///
    /// Canopy's own folder is closed as well: the sign-ins of other sessions
    /// are in it. The second key is for Claude's Read tool, which that sandbox
    /// is not around.
    private var sandboxSettingsJSON: String {
        #"{"sandbox":{"enabled":true,"allowUnsandboxedCommands":false,"filesystem":{"denyRead":["~/.config/canopy"]}},"permissions":{"deny":["Read(~/.config/canopy/**)"]}}"#
    }

    /// Runs the agent in a virtual machine, which brings its own copy of it.
    var usesVM: Bool { self == .dockerSbx || self == .appleContainer }

    /// Human-readable name, so the four sandbox pickers and Session Info
    /// stop each carrying their own copy of these strings -- that duplication
    /// is why `.claudeNative` reached only two of the four pickers.
    var displayName: String {
        switch self {
        case .off: return "Off"
        case .canopy: return "Canopy sandbox"
        case .claudeNative: return "Claude sandbox (Bash only)"
        case .dockerSbx: return "Docker Sandbox (sbx)"
        case .appleContainer: return "Apple container"
        }
    }

    /// Whether `claude` runs as a plain host process, so the host's
    /// `claude agents --json` registry actually describes it.
    ///
    /// `.claudeNative` qualifies: Seatbelt confines what Bash may touch, but
    /// the process is an ordinary host grandchild of Canopy's PTY shell.
    /// `.appleContainer` does not -- it writes its registry entry into the
    /// bind-mounted host ~/.claude, but the pid is a guest-namespace pid.
    /// `.dockerSbx` shares nothing of ~/.claude at all.
    var reportsToHostAgentRegistry: Bool { !usesVM }

    /// Whether the registry entry this backend writes can be trusted to say
    /// *which conversation* a session is running.
    ///
    /// A wider set than `reportsToHostAgentRegistry`. `.appleContainer`
    /// bind-mounts ~/.claude, so its entry and its transcript both land on the
    /// host -- which is precisely why Canopy can read its transcript at all.
    ///
    /// The guest-namespace pid is no obstacle to identity. Nothing here
    /// resolves a pid to a host process; it only compares one against a pid
    /// the same entry reported earlier, and a guest pid is stable for the
    /// process that owns it. `startedAt` is namespace-independent, so the pair
    /// works as an opaque equality token inside a container exactly as outside.
    ///
    /// `.dockerSbx` shares nothing of ~/.claude, so nothing about it can be
    /// believed.
    var reportsHostRegistryIdentity: Bool {
        reportsToHostAgentRegistry || self == .appleContainer
    }

    /// Whether Canopy resumes conversations on this backend. It looks for the
    /// transcript on the host: the Apple container backend bind-mounts
    /// ~/.claude from there, while sbx keeps it inside the microVM.
    var supportsResume: Bool { self != .dockerSbx }

    /// Builds the full command sent to the terminal for this backend.
    ///
    /// - `.dockerSbx`: `sbx create` once per folder, then
    ///   `sbx run --name <name> claude -- [claude-flags]`.
    ///   The `--` is always included so flags appended later (like `--resume`)
    ///   are passed to claude, not to sbx.
    /// - `.appleContainer`: host-side guards, then
    ///   `container run ... [container-flags] <image> sh -c '<settle>; exec claude [claude-flags] "$@"' claude`.
    ///   `"$PWD"` / `"$HOME"` are expanded by the shell the command is typed
    ///   into, which already runs in the worktree. The worktree is mounted at
    ///   its host path so session JSONLs land in the same
    ///   `~/.claude/projects/<munged-cwd>` directory as unsandboxed runs.
    ///   Details that exist for a reason:
    ///   - The guards create `~/.claude`/`~/.claude.json` so the mounts don't
    ///     fail on machines that never ran claude on the host.
    ///   - `--env`: the runtime forces TERM=xterm and strips COLORTERM/LANG,
    ///     degrading Claude Code's renderer; slim images only ship C.UTF-8.
    ///     DISABLE_AUTOUPDATER stops claude re-downloading updates into the
    ///     ephemeral container layer on every session.
    ///   - The sh wrapper waits (max 5s) for the container PTY to receive a
    ///     real window size: it briefly reads 0x0 at startup, which made
    ///     claude lay out for 80 columns and garble the terminal. Its `"$@"`
    ///     forwards externally appended args (`--resume`) to claude; the
    ///     trailing `claude` word is $0.
    ///   - With an empty image the command still targets `container run` --
    ///     it fails loudly rather than silently dropping isolation.
    /// `extraMountPaths`: additional host paths mounted at themselves.
    /// Used to mount the project's MAIN repository into worktree sessions --
    /// a worktree's `.git` file points at the main repo, so without that
    /// mount every git operation inside the container fails.
    /// `disableAltScreen`: containers don't inherit the host PTY environment,
    /// so the alternate-screen opt-out (see `CanopySettings.disableAltScreen`)
    /// must be injected as a `--env` flag here.
    func claudeCommand(claudeFlags: String, sbxFlags: String, containerImage: String, containerFlags: String, extraMountPaths: [String] = [], disableAltScreen: Bool, vmName: String? = nil) -> String {
        var parts: [String]
        let flags = claudeFlags.trimmingCharacters(in: .whitespaces)
        switch self {
        case .off, .canopy:
            // `launchPlan` puts Canopy's sandbox in front.
            parts = ["claude"]
        case .claudeNative:
            // --settings takes inline JSON as well as a path (verified on
            // 2.1.224), so nothing is written to disk. A file would be the
            // wrong answer twice over: a .claude/settings.local.json in the
            // worktree is a PROJECT-scope source, which per the docs cannot
            // set the sandbox keys at all, and it would litter the user's repo
            // beyond the session.
            //
            // Payload is the minimum on purpose: --settings MERGES with the
            // user's own settings, so their allowedDomains, credentials and
            // excludedCommands still apply. Canopy inventing an allowlist here
            // would fight their configuration.
            //
            // One shell token: the blob contains {, } and " and must not split.
            parts = ["claude", "--settings", Self.shellSingleQuoted(sandboxSettingsJSON)]
        case .dockerSbx:
            let sbx = sbxFlags.trimmingCharacters(in: .whitespaces)
            var workspaces = extraMountPaths
                .map { Self.realResolvedPath($0) }
                .filter { !$0.isEmpty }
                .map { Self.shellSingleQuoted($0) }
            // Extra workspaces are POSITIONAL arguments to `sbx run`
            // (`sbx run [AGENT] [PATH...]`), and naming any of them means
            // naming the cwd as "." too. Without this the worktree's `.git`
            // pointer dangles inside the sandbox and every git command fails
            // with "not a git repository" (reproduced on sbx 0.38.0).
            //
            // Writable, NOT ":ro": a worktree commit writes objects into the
            // main repo's .git, so a read-only mount would break committing.
            //
            // `sbx create` needs the "." even alone: without a path it makes
            // a sandbox with no folder in it.
            if !workspaces.isEmpty || vmName != nil { workspaces.insert(".", at: 0) }
            let launch = ([sbx, "claude"] + workspaces).filter { !$0.isEmpty }.joined(separator: " ")
            if let vmName, sbx.split(separator: " ").contains("--rm") {
                // `--rm` belongs to `run` alone. Canopy stopping the sandbox
                // does not remove it, so the next launch does.
                parts = ["sbx rm --force \(vmName) 2>/dev/null; sbx run --name \(vmName) \(launch)"]
            } else if let vmName {
                // Made once, then attached to. sbx refuses to start an
                // existing sandbox with the folders or `--memory` it was made
                // with (0.57), which left every later launch without Claude.
                parts = ["{ sbx ls -q 2>/dev/null | grep -qxF \(vmName) || sbx create --name \(vmName) \(launch); } && sbx run --name \(vmName) claude"]
            } else {
                parts = ["sbx run \(launch)"]
            }
            // Everything after this reaches claude, not sbx.
            parts.append("--")
        case .appleContainer:
            var run = #"mkdir -p "$HOME/.claude"; [ -f "$HOME/.claude.json" ] || printf '{}' > "$HOME/.claude.json"; [ -f "$HOME/.gitconfig" ] || touch "$HOME/.gitconfig"; container run -it --rm --env TERM=xterm-256color --env COLORTERM=truecolor --env LANG=C.UTF-8 --env LC_ALL=C.UTF-8 --env DISABLE_AUTOUPDATER=1"#
            if disableAltScreen {
                run += " --env CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1"
            }
            if let vmName {
                run += " --name \(vmName)"
            }
            run += #" --volume "$PWD":"$PWD""#
            for path in extraMountPaths {
                // Mount the path git recorded: macOS /tmp-style symlinks must
                // resolve or the in-container path won't match .git contents.
                let resolved = Self.realResolvedPath(path)
                if !resolved.isEmpty {
                    // Single quotes: in double ones a folder named `$(…)`
                    // would be run by the shell this is typed into.
                    run += " --volume \(Self.shellSingleQuoted("\(resolved):\(resolved)"))"
                }
            }
            // .gitconfig is read-only: a sandboxed agent writing an alias or
            // core.hooksPath there would execute on the HOST the next time
            // the user runs git. The other mounts must stay writable
            // (sessions land in ~/.claude; worktree commits write objects
            // into the main repo's .git).
            run += #" --volume "$HOME/.claude":/root/.claude --volume "$HOME/.claude.json":/root/.claude.json --volume "$HOME/.gitconfig":/root/.gitconfig:ro --workdir "$PWD""#
            parts = [run]
            let extra = containerFlags.trimmingCharacters(in: .whitespaces)
            if !extra.isEmpty {
                parts.append(extra)
            }
            let image = containerImage.trimmingCharacters(in: .whitespaces)
            if !image.isEmpty {
                // One shell token: spaces/metacharacters in the user-supplied
                // image name must not split or inject.
                parts.append(Self.shellSingleQuoted(image))
            }
            // The invocation lives inside the wrapper's single quotes: a
            // single quote in user flags would terminate the string early
            // and leak tokens into the shell. POSIX-escape them.
            let escapedFlags = flags.replacingOccurrences(of: "'", with: #"'\''"#)
            let claudeInvocation = escapedFlags.isEmpty ? "claude" : "claude \(escapedFlags)"
            parts.append(#"sh -c 'i=0; while [ "$(stty size 2>/dev/null)" = "0 0" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done; exec \#(claudeInvocation) "$@"' claude"#)
            return parts.joined(separator: " ")
        }
        if !flags.isEmpty {
            parts.append(flags)
        }
        return parts.joined(separator: " ")
    }

    /// What the Docker sandbox for a folder is called. It comes from the folder
    /// alone, so that a later launch finds the same one. sbx's own choice,
    /// `claude-<last part of the path>`, is the same for two projects with a
    /// worktree of one name, and the second then cannot start.
    static func dockerSandboxName(for folder: String) -> String {
        let path = realResolvedPath(folder)
        let words = (path as NSString).lastPathComponent.lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let label = words.joined(separator: "-").prefix(40).split(separator: "-").joined(separator: "-")
        let hash = SHA256.hash(data: Data(path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return ["canopy", label, hash].filter { !$0.isEmpty }.joined(separator: "-")
    }

    /// What a session's container is called, so that Canopy can stop it.
    static func containerName(for sessionId: UUID) -> String {
        "canopy-\(sessionId.uuidString.lowercased())"
    }

    /// Whether a sandboxed container session may run in this directory.
    /// Mounting $HOME (or an ancestor of it) overlaps the ~/.claude state
    /// mounts: observed to silently drop the workdir mount -- claude sees an
    /// empty project -- or hang the VM unkillably.
    static func isUnsafeContainerWorkingDirectory(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let resolved = realResolvedPath(path)
        let resolvedHome = realResolvedPath(home)
        if resolved == "/" { return true }
        return resolved == resolvedHome || resolvedHome.hasPrefix(resolved + "/")
    }

    /// realpath(3): resolves symlinks the way git records paths (e.g.
    /// /tmp -> /private/tmp). NSString.resolvingSymlinksInPath is unsuitable
    /// here -- it strips the /private prefix instead of adding it. Returns
    /// the input unchanged when the path doesn't exist.
    static func realResolvedPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Wraps a user-supplied value as ONE shell token, escaping embedded
    /// single quotes (which would otherwise terminate the quoting and leak
    /// the rest as shell tokens).
    static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

/// A sandbox choice as it is saved: one this version knows, or the name of one it
/// does not. An unknown name is kept and written back. Reading it as "no sandbox"
/// would start an agent unprotected after going back to an older version.
struct SandboxChoice: Codable, Hashable, Sendable {
    let backend: SandboxBackend?
    let unknownName: String?

    /// Stands for a saved value that is not even a name.
    static let unreadable = SandboxChoice(name: "unreadable")

    init(_ backend: SandboxBackend) {
        self.backend = backend
        unknownName = nil
    }

    private init(name: String) {
        backend = SandboxBackend(rawValue: name)
        unknownName = backend == nil ? name : nil
    }

    init(from decoder: Decoder) throws {
        let name = try? decoder.singleValueContainer().decode(String.self)
        self = name.map(Self.init(name:)) ?? .unreadable
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(backend?.rawValue ?? unknownName ?? "")
    }
}

/// A virtual machine that one tab's agent runs in. It outlives the command that
/// started it, so Canopy has to stop it by name.
struct SessionVM: Equatable, Sendable {
    let backend: SandboxBackend
    let name: String

    var stopCommand: String {
        backend == .dockerSbx ? "sbx stop \(name)" : "container stop \(name)"
    }
}

/// App-wide settings, saved by `AppState` through `StateFile`.
struct CanopySettings: SavedValue {
    /// Automatically run `claude` when opening a new terminal session.
    var autoStartClaude: Bool

    /// The agent new sessions run, unless their project names another.
    var defaultAgent: AgentKind = .claude

    /// Flags passed to each agent at launch, by agent name. Dictionary keys are
    /// plain text so that an agent this version does not know is kept.
    var agentFlags = ["claude": "--permission-mode auto"]

    var claudeFlags: String {
        get { agentFlags["claude"] ?? "" }
        set { agentFlags["claude"] = newValue }
    }

    /// Whether to ask for confirmation before closing a session.
    var confirmBeforeClosing: Bool

    /// Path to the IDE application used for "Open in IDE".
    /// Defaults to Cursor.
    var idePath: String

    /// Path to the terminal application used for "Open in Terminal".
    /// Defaults to Terminal.app.
    var terminalPath: String

    /// Whether to show macOS notifications when a session finishes.
    var notifyOnFinish: Bool

    /// Notify when a session becomes blocked waiting on the user. Separate
    /// from notifyOnFinish because it is the more urgent of the two: a
    /// finished session costs you nothing, a stalled one costs you the turn.
    var notifyOnNeedsInput: Bool

    /// Keep the terminal scroll bar by opting Claude Code out of the
    /// alternate screen buffer (CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1).
    /// Claude Code ≥ 2.1.206 renders in the alt buffer, where SwiftTerm has
    /// no scrollback and disables its scroller (#40).
    var disableAltScreen: Bool

    /// Whether to check GitHub for a newer Canopy release on launch (rate-limited to once per day).
    var checkForUpdatesOnLaunch: Bool

    /// Which sandbox backend (if any) Claude Code sessions run inside. Saved
    /// under the name it had when there was only Claude.
    var sandboxChoice: SandboxChoice

    var sandboxBackend: SandboxBackend {
        get { sandboxChoice.backend ?? .off }
        set { sandboxChoice = SandboxChoice(newValue) }
    }

    /// Set when the saved sandbox is not one this version can run.
    var unknownSandbox: String? { sandboxChoice.unknownName }

    /// The sandbox of all agents but Claude.
    var otherAgentsSandbox = SandboxChoice(.canopy)

    /// More that agents in Canopy's sandbox may change, and may not even read.
    var sandboxWritable: [String] = []
    var sandboxHidden: [String] = []

    /// Additional flags passed to `sbx run` (e.g. "--memory 8g").
    var sbxFlags: String

    /// OCI image used by the Apple container backend. The default is built
    /// in-app (Settings > Build Image) from `ContainerImageBuilder.dockerfile`.
    var containerImage: String

    /// Additional flags passed to `container run` (e.g. "--memory 8g --cpus 8").
    var containerFlags: String

    /// Path to the GitHub CLI (`gh`). Used for PR status in the status bar.
    var ghPath: String

    /// Path to the sandbox CLI (`sbx`). Used for sandboxed sessions.
    var sbxPath: String

    /// Path to Apple's `container` CLI. Used by the Apple container backend.
    var containerPath: String

    var ideName: String {
        ((idePath as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    var terminalName: String {
        ((terminalPath as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    init(autoStartClaude: Bool = true, claudeFlags: String = "--permission-mode auto", confirmBeforeClosing: Bool = true, idePath: String = "/Applications/Cursor.app", terminalPath: String = "/System/Applications/Utilities/Terminal.app", notifyOnFinish: Bool = true, notifyOnNeedsInput: Bool = true, disableAltScreen: Bool = true, checkForUpdatesOnLaunch: Bool = true, sandboxBackend: SandboxBackend = .off, sbxFlags: String = "", containerImage: String = "canopy-claude", containerFlags: String = "", ghPath: String? = nil, sbxPath: String? = nil, containerPath: String? = nil) {
        self.autoStartClaude = autoStartClaude
        agentFlags["claude"] = claudeFlags
        self.confirmBeforeClosing = confirmBeforeClosing
        self.idePath = idePath
        self.terminalPath = terminalPath
        self.notifyOnFinish = notifyOnFinish
        self.notifyOnNeedsInput = notifyOnNeedsInput
        self.disableAltScreen = disableAltScreen
        self.checkForUpdatesOnLaunch = checkForUpdatesOnLaunch
        self.sandboxChoice = SandboxChoice(sandboxBackend)
        self.sbxFlags = sbxFlags
        self.containerImage = containerImage
        self.containerFlags = containerFlags
        self.ghPath = ghPath ?? Self.detectCLI("gh")
        self.sbxPath = sbxPath ?? Self.detectCLI("sbx")
        self.containerPath = containerPath ?? Self.detectCLI("container")
    }

    /// Detects a CLI tool by checking common Homebrew and system paths.
    private static func detectCLI(_ name: String) -> String {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case autoStartClaude, defaultAgent, agentFlags, confirmBeforeClosing, idePath, terminalPath
        case notifyOnFinish, notifyOnNeedsInput, disableAltScreen, checkForUpdatesOnLaunch
        case sandboxChoice = "sandboxBackend"
        case otherAgentsSandbox, sandboxWritable, sandboxHidden
        case sbxFlags, containerImage, containerFlags, ghPath, sbxPath, containerPath
    }

    /// Keys of older versions: the sandbox before it was a choice, and Claude's
    /// flags before there were other agents. Decode-only.
    private enum LegacyCodingKeys: String, CodingKey {
        case useSandbox, claudeFlags
    }

    /// Fields that held something unreadable and took their default. Not saved.
    private(set) var lostPieces = 0

    /// Nothing is known about the sandbox any more, so nothing starts until the
    /// user chooses one. The plain defaults would mean "Off".
    static var afterLosingEverything: CanopySettings {
        var settings = CanopySettings()
        settings.sandboxChoice = .unreadable
        settings.otherAgentsSandbox = .unreadable
        return settings
    }

    /// The lost save may be the one that turned the sandbox on.
    var asBackup: CanopySettings {
        var settings = self
        if sandboxBackend == .off { settings.sandboxChoice = .unreadable }
        if otherAgentsSandbox.backend == .off { settings.otherAgentsSandbox = .unreadable }
        return settings
    }

    /// Each field is read on its own: one of the wrong type costs that field,
    /// not every setting, and above all not the sandbox.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        var lost = 0
        func read<T: Decodable, Key>(_ key: Key, in container: KeyedDecodingContainer<Key>) -> T? {
            do {
                return try container.decodeIfPresent(T.self, forKey: key)
            } catch {
                lost += 1
                return nil
            }
        }
        func read<T: Decodable>(_ key: CodingKeys) -> T? { read(key, in: container) }
        self.init(
            autoStartClaude: read(.autoStartClaude) ?? true,
            claudeFlags: read(.claudeFlags, in: legacy) ?? "--permission-mode auto",
            confirmBeforeClosing: read(.confirmBeforeClosing) ?? true,
            idePath: read(.idePath) ?? "/Applications/Cursor.app",
            terminalPath: read(.terminalPath) ?? "/System/Applications/Utilities/Terminal.app",
            notifyOnFinish: read(.notifyOnFinish) ?? true,
            notifyOnNeedsInput: read(.notifyOnNeedsInput) ?? true,
            disableAltScreen: read(.disableAltScreen) ?? true,
            checkForUpdatesOnLaunch: read(.checkForUpdatesOnLaunch) ?? true,
            sbxFlags: read(.sbxFlags) ?? "",
            containerImage: read(.containerImage) ?? "canopy-claude",
            containerFlags: read(.containerFlags) ?? "",
            ghPath: read(.ghPath),
            sbxPath: read(.sbxPath),
            containerPath: read(.containerPath)
        )
        if let agent: AgentKind = read(.defaultAgent) { defaultAgent = agent }
        if let flags: [String: String] = read(.agentFlags) { agentFlags.merge(flags) { $1 } }
        if let choice: SandboxChoice = read(.sandboxChoice) {
            sandboxChoice = choice
            if choice == .unreadable { lost += 1 }
        } else {
            do {
                sandboxBackend = try legacy.decodeIfPresent(Bool.self, forKey: .useSandbox) == true ? .dockerSbx : .off
            } catch {
                sandboxChoice = .unreadable
                lost += 1
            }
        }
        if let choice: SandboxChoice = read(.otherAgentsSandbox) {
            otherAgentsSandbox = choice
            if choice == .unreadable { lost += 1 }
        }
        sandboxWritable = read(.sandboxWritable) ?? []
        let lostBefore = lost
        sandboxHidden = read(.sandboxHidden) ?? []
        if lost > lostBefore {
            // Agents could read what was hidden from them.
            if sandboxBackend == .canopy { sandboxChoice = .unreadable }
            if otherAgentsSandbox.backend == .canopy { otherAgentsSandbox = .unreadable }
        }
        lostPieces = lost
    }

    /// The sandbox of an agent's tabs that have no choice of their own.
    func sandboxChoice(for agent: AgentKind, in project: Project?) -> SandboxChoice {
        agent == .claude
            ? project?.sandboxChoice ?? sandboxChoice
            : project?.otherAgentsSandbox ?? otherAgentsSandbox
    }

    /// The full command sent to the terminal when auto-starting.
    /// See `SandboxBackend.claudeCommand` for the per-backend shapes.
    var claudeCommand: String {
        sandboxBackend.claudeCommand(
            claudeFlags: claudeFlags,
            sbxFlags: sbxFlags,
            containerImage: containerImage,
            containerFlags: containerFlags,
            disableAltScreen: disableAltScreen
        )
    }
}
