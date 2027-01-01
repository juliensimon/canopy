import SwiftUI
import AppKit

/// Controls how tabs are ordered in the tab bar and sidebar.
enum TabSortMode: String, CaseIterable {
    case manual = "Manual"
    case name = "Name"
    case project = "Project"
    case creationDate = "Creation Date"
    case workingDirectory = "Directory"
}

/// Global application state shared across views.
///
/// Owns sessions, projects, and the active selection.
/// Views observe this via @EnvironmentObject.
@MainActor
final class AppState: ObservableObject {
    @Published var sessions: [SessionInfo] = []
    @Published var activeSessionId: UUID?
    @Published var selectedProjectId: UUID?
    @Published var projects: [Project] = []
    @Published var tabSortMode: TabSortMode = .manual

    /// Terminal sessions keyed by session ID. Kept alive across tab switches.
    var terminalSessions: [UUID: TerminalSession] = [:]

    /// Split terminal sessions keyed by session ID. Ephemeral — not persisted.
    var splitTerminalSessions: [UUID: TerminalSession] = [:]

    /// Tracks which sessions currently have an open split terminal.
    @Published var splitSessionIds: Set<UUID> = []

    /// App settings (auto-start claude, flags, etc.)
    ///
    /// Loaded in `init` rather than as a stored-property default, because a
    /// property initializer cannot see the injected `configDir` -- it always
    /// resolved the real ~/.config/canopy/settings.json, so a test with a temp
    /// config dir was isolated for sessions and projects but not for settings.
    @Published var settings: CanopySettings

    /// Saved prompts for the prompt library.
    @Published var prompts: [SavedPrompt] = []

    /// UI triggers for sheets
    @Published var showNewWorktreeSheet = false
    /// When set, the worktree sheet preselects this project
    @Published var worktreeSheetProjectId: UUID?
    @Published var showAddProjectSheet = false
    @Published var showSettings = false
    @Published var showCommandPalette = false
    /// Whether the Activity dashboard is currently shown.
    @Published var showActivity = false
    @Published var showTerminalSearch = false
    @Published var terminalSearchQuery: String = ""
    @Published var showCloseConfirmation = false
    @Published var pendingCloseSessionId: UUID?

    /// Tracks which project sections are expanded in the sidebar
    @Published var expandedProjects: Set<UUID> = []

    /// Tracks worktree setup progress for UI feedback
    @Published var worktreeSetupInProgress = false
    @Published var worktreeSetupStatus: String?

    /// Pre-loaded activity data, populated at startup so the dashboard opens instantly.
    @Published var cachedActivityResult: ActivityDataService.ActivityResult?
    @Published var activityIndexing = false

    /// Result of the most recent update check.
    @Published var updateStatus: UpdateStatus = .unknown

    /// Git status for the currently active session.
    @Published var activeGitStatus: GitStatusInfo?

    /// Model, reasoning effort, and context size of the active session's most
    /// recent Claude turn. Nil when that session has never run Claude, or has
    /// not written a transcript yet.
    @Published var activeSessionContext: SessionContext?

    /// Git diff stats per session, keyed by session ID. Used by sidebar rows.
    @Published var sessionDiffStats: [UUID: GitDiffStat] = [:]

    /// Commits ahead of upstream per session, keyed by session ID.
    @Published var sessionCommitsAhead: [UUID: Int] = [:]

    /// Open PR count per session, keyed by session ID. Used by sidebar rows.
    @Published var sessionPRCount: [UUID: Int] = [:]

    /// Cached PR data per repo path, to avoid hitting gh CLI every poll cycle.
    private var cachedPRsByRepo: [String: [GitPRInfo]] = [:]
    private var lastPRRefreshByRepo: [String: Date] = [:]
    private var gitPollTask: Task<Void, Never>?

    private let lastUpdateCheckKey = "canopy.lastUpdateCheck"
    private let updateCheckInterval: TimeInterval = 24 * 60 * 60

    /// What went wrong reading or writing saved state, in words for the user.
    @Published var stateProblem: String?

    /// Files that could not be read. Saving over one would destroy it.
    private var unreadableFiles: Set<String> = []
    private var didLoadSessions = false

    /// When true, session mutations skip saving (app is terminating).
    var isTerminating = false

    private let git = GitService()

    /// Injected config directory for persistence. Defaults to ~/.config/canopy.
    private let configDir: String

    static var defaultConfigDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".config/canopy")
    }

    init(configDir: String? = nil) {
        let resolvedConfigDir = configDir ?? Self.defaultConfigDir
        self.configDir = resolvedConfigDir
        self.settings = CanopySettings()
        if let saved = load(settingsFile) { settings = saved }
        installKeyboardShortcutObservers()
    }

    private func installKeyboardShortcutObservers() {
        // queue: .main guarantees the closure runs on the main thread, but
        // Swift 6 sees it as @Sendable and won't let it touch @MainActor state
        // without a runtime witness. MainActor.assumeIsolated provides exactly
        // that — a safe assertion that we're already on the main actor.
        NotificationCenter.default.addObserver(forName: .canopyShowCommandPalette, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showCommandPalette = true }
        }
        NotificationCenter.default.addObserver(forName: .canopyShowTerminalSearch, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showTerminalSearch = true }
        }
        NotificationCenter.default.addObserver(forName: .canopyShowActivity, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.selectActivity() }
        }
        NotificationCenter.default.addObserver(forName: .canopyToggleSplitTerminal, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let id = self.activeSessionId else { return }
                self.toggleSplitTerminal(for: id)
            }
        }
        NotificationCenter.default.addObserver(forName: .canopySelectTab, object: nil, queue: .main) { [weak self] note in
            // Extract the Sendable Int out of the non-Sendable Notification
            // before crossing into the main-actor isolation domain.
            guard let index = note.object as? Int else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let sessions = self.orderedSessions
                if index <= sessions.count {
                    self.selectSession(sessions[index - 1].id)
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .canopySelectSession, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["sessionId"] as? UUID else { return }
            MainActor.assumeIsolated {
                self?.selectSession(id)
                if let app = NSApp {
                    app.activate(ignoringOtherApps: true)
                }
            }
        }
    }

    var activeSession: SessionInfo? {
        sessions.first { $0.id == activeSessionId }
    }

    var orderedSessions: [SessionInfo] {
        switch tabSortMode {
        case .manual:
            return sessions
        case .name:
            return sessions.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .creationDate:
            return sessions.sorted { $0.createdAt < $1.createdAt }
        case .workingDirectory:
            return sessions.sorted { $0.workingDirectory.localizedCaseInsensitiveCompare($1.workingDirectory) == .orderedAscending }
        case .project:
            return sessions.sorted { a, b in
                let aProject = projects.first { $0.id == a.projectId }
                let bProject = projects.first { $0.id == b.projectId }
                let aName = aProject?.name ?? "\u{FFFF}"
                let bName = bProject?.name ?? "\u{FFFF}"
                if aName != bName { return aName.localizedCaseInsensitiveCompare(bName) == .orderedAscending }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    var selectedProject: Project? {
        projects.first { $0.id == selectedProjectId }
    }

    /// When selecting a session, clear the project selection (and vice versa).
    /// No-op when `id` does not match a live session (stale notification
    /// for a closed session, or observer on a different AppState instance).
    func selectSession(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        activeSessionId = id
        selectedProjectId = nil
        showActivity = false
    }

    func selectProject(_ id: UUID) {
        activeSessionId = nil
        selectedProjectId = id
        showActivity = false
    }

    func selectActivity() {
        activeSessionId = nil
        selectedProjectId = nil
        showActivity = true
    }

    // MARK: - Session Management

    /// Returns (or creates) the TerminalSession for a given session ID.
    func terminalSession(for sessionInfo: SessionInfo) -> TerminalSession {
        if let existing = terminalSessions[sessionInfo.id] {
            return existing
        }
        let ts = TerminalSession(id: sessionInfo.id, workingDirectory: sessionInfo.workingDirectory, disableAltScreen: settings.disableAltScreen)
        ts.onActivityChange = { [weak self] sessionId, old, new in
            // The status bar counts every session but only watches this object.
            self?.objectWillChange.send()
            self?.pendingNotifications.removeValue(forKey: sessionId)?.cancel()
            guard let kind = Self.notification(from: old, to: new) else { return }
            self?.notify(kind, for: sessionId, ifStill: new)
        }
        ts.onOutputSettled = { [weak self] sessionId in
            self?.refreshClaudeIdentities(for: sessionId)
        }
        terminalSessions[sessionInfo.id] = ts
        return ts
    }

    enum SessionNotification { case finished, needsInput, failed }

    /// Which change in a session's activity is worth interrupting you for.
    static func notification(
        from old: SessionActivity, to new: SessionActivity
    ) -> SessionNotification? {
        guard old != new else { return nil }
        switch new {
        case .justFinished: return .finished
        case .needsInput: return .needsInput
        case .failed: return .failed
        case .idle, .working: return nil
        }
    }

    /// Replaced in tests: `NotificationService.shared` needs a real app bundle.
    var postSessionNotification: (
        _ title: String, _ subtitle: String, _ sessionId: UUID, _ body: String
    ) -> Void = {
        NotificationService.shared.postSession(title: $0, subtitle: $1, sessionId: $2, body: $3)
    }

    private var pendingNotifications: [UUID: Task<Void, Never>] = [:]

    /// Waits a moment first. An approval that an agent's own rules answer at
    /// once never needed you, and a hostile file being printed can flip a
    /// status thousands of times a second.
    private func notify(
        _ kind: SessionNotification, for sessionId: UUID, ifStill activity: SessionActivity
    ) {
        pendingNotifications[sessionId] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.pendingNotifications[sessionId] = nil
            guard self.terminalSessions[sessionId]?.activity == activity else { return }
            self.notify(kind, for: sessionId)
        }
    }

    private func notify(_ kind: SessionNotification, for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let terminal = terminalSessions[sessionId] else { return }

        switch kind {
        case .finished, .failed:
            guard settings.notifyOnFinish, !NSApp.isActive else { return }
        case .needsInput:
            // Unlike the others, this fires even when Canopy is the active app
            // -- unless the blocked session IS the tab on screen, where you can
            // already see it. You are usually looking at a different tab while
            // another blocks, and a blocked session stays blocked until
            // answered.
            guard settings.notifyOnNeedsInput,
                  !NSApp.isActive || sessionId != activeSessionId else { return }
        }

        let projectName = projects.first(where: { $0.id == session.projectId })?.name
        postSessionNotification(
            projectName ?? "Canopy", session.name, sessionId,
            kind == .finished ? NotificationService.finishedBody : terminal.activityDescription
        )
    }

    // MARK: - Claude Session Identity

    /// Replaced in tests.
    var fetchClaudeAgents: () async -> [ClaudeAgent]? = { await ClaudeAgentsService.fetch() }

    private var identityRefresh: Task<Void, Never>?
    private var identityRefreshRequested = false
    private var identityFailures = 0
    private static let maxIdentityFailures = 3
    /// How long to stop asking after that many failures in a row.
    var identityPause: TimeInterval = 600
    private var identityPausedUntil = Date.distantPast

    /// Asks Claude Code which conversations are running.
    ///
    /// Called when a session's terminal goes quiet, never on a timer: an id
    /// only changes when Claude starts or is told to `/clear`, and both print.
    /// One `claude agents --json` covers every session, so requests made while
    /// one is running share a single follow-up.
    func refreshClaudeIdentities(for sessionId: UUID) {
        guard Date() >= identityPausedUntil,
              let session = sessions.first(where: { $0.id == sessionId }),
              sandboxBackend(for: session).reportsHostRegistryIdentity else { return }
        guard identityRefresh == nil else {
            identityRefreshRequested = true
            return
        }

        identityRefresh = Task { @MainActor [weak self] in
            while let self {
                if let agents = await self.fetchClaudeAgents() {
                    self.identityFailures = 0
                    self.adoptClaudeIdentities(agents)
                } else {
                    self.identityFailures += 1
                    if self.identityFailures >= Self.maxIdentityFailures {
                        // Not an error state: sessions Canopy launched already
                        // have an id. Only following `/clear` is lost.
                        NSLog("Canopy: `claude agents --json` unavailable; not asking for a while")
                        self.identityFailures = 0
                        self.identityPausedUntil = Date().addingTimeInterval(self.identityPause)
                    }
                }
                guard self.identityRefreshRequested, Date() >= self.identityPausedUntil else { break }
                self.identityRefreshRequested = false
            }
            self?.identityRefresh = nil
        }
    }

    /// Updates which conversation each tab is running from the output of
    /// `claude agents --json`. What a session is *doing* comes from its
    /// terminal instead; see `TerminalSession.handleStatusPayload`.
    ///
    /// Read for every backend whose registry entry lands on the host
    /// (`reportsHostRegistryIdentity`: `.off`, `.claudeNative`,
    /// `.appleContainer`). A container bind-mounts ~/.claude, which is the same
    /// reason its transcript is readable at all. `.dockerSbx` shares nothing of
    /// ~/.claude and is excluded.
    func adoptClaudeIdentities(_ agents: [ClaudeAgent]) {
        for session in sessions {
            let backend = sandboxBackend(for: session)
            guard backend.reportsHostRegistryIdentity,
                  let terminal = terminalSessions[session.id] else { continue }

            // Ambiguous means two claudes under one directory (a split
            // terminal, or one the user started by hand). Canopy cannot know
            // which is this tab's, and guessing binds it to the wrong
            // transcript -- so keep the existing behaviour.
            guard case .one(let agent) = ClaudeAgentsService.agent(
                forWorktree: session.workingDirectory, in: agents,
                preferring: terminal.adoptedClaudeProcess
            ) else { continue }

            // Fill in a missing id only -- never replace one we already have.
            // Overwriting would reintroduce exactly the hijack loadSessions
            // was hardened against: the tab's claude exits, the user runs a
            // plain `claude` in that worktree, and Canopy adopts a stranger's
            // conversation and --resumes into it. An established id is user
            // data. The startedAt guard additionally rejects a claude that was
            // already running in the worktree before this tab opened.
            // Started after this tab opened, so it is this tab's claude and
            // not one the user already had running in the worktree.
            let isOurs = agent.startedAt.map {
                Date(timeIntervalSince1970: $0 / 1000) >= terminal.openedAt
            } ?? false

            // Adopting an *unknown* id stays host-only. A container session is
            // always launched with `--session-id`, so it has nothing to adopt,
            // and taking an id from an entry whose process we cannot verify is
            // the hijack the never-overwrite rule exists to stop.
            if session.agentSessionId == nil, isOurs,
               backend.reportsToHostAgentRegistry {
                terminal.adoptedClaudeProcess = agent.processIdentity
                assignClaudeSessionId(agent.sessionId, to: session.id)
            } else if session.agentSessionId == agent.sessionId, isOurs,
                      terminal.adoptedClaudeProcess == nil {
                // Nothing to adopt -- we already hold this id, because
                // loadSessions restored it and the tab launched
                // `claude --resume <id>`. Record whose process it is anyway,
                // or the tab could never recognise a later re-key. This is the
                // common path: most `/clear`s happen in a resumed session.
                terminal.adoptedClaudeProcess = agent.processIdentity
            } else if let owned = terminal.adoptedClaudeProcess,
                      let reporting = agent.processIdentity,
                      owned == reporting {
                // The one case where replacing an established id is right:
                // `/clear` does not restart claude, it re-keys the running
                // process and starts a fresh transcript. Keeping the old id
                // pins the transcript viewer, the token counts and the status
                // bar to a file that will never change again, and makes the
                // next launch `--resume` the conversation the user cleared.
                //
                // Narrow on purpose. This is still the same process we took
                // ownership of, so it is not the hijack the never-overwrite
                // rule exists to stop -- that is a *different* claude in the
                // same directory, which fails on pid or start time.
                assignClaudeSessionId(agent.sessionId, to: session.id)
            }
        }
    }

    // MARK: - Git Status Polling

    /// Fetches git status for the active session and updates `activeGitStatus`.
    func refreshGitStatus() async {
        guard let session = activeSession else {
            activeGitStatus = nil
            return
        }
        let sessionId = session.id
        let path = session.workingDirectory
        guard await git.isGitRepo(path: path) else {
            applyGitStatus(nil, readFor: sessionId)
            return
        }

        let diff = await git.diffStat(repoPath: path)
        let ahead = await git.commitsAhead(repoPath: path)

        // Cache PRs per repo path (60s TTL)
        let prs: [GitPRInfo]
        let lastRefresh = lastPRRefreshByRepo[path] ?? .distantPast
        if Date().timeIntervalSince(lastRefresh) > 60 {
            prs = await git.openPRs(repoPath: path)
            cachedPRsByRepo[path] = prs
            lastPRRefreshByRepo[path] = Date()
        } else {
            prs = cachedPRsByRepo[path] ?? []
        }

        applyGitStatus(
            GitStatusInfo(
                diffStat: diff, commitsAhead: ahead,
                openPRs: prs, changedFiles: diff?.changedFiles ?? []
            ),
            readFor: sessionId
        )
    }

    /// Publishes a git status that was read for `sessionId`, unless the user
    /// has switched sessions in the meantime -- issue #28 was this race,
    /// one session's git state landing under another's name.
    ///
    /// Both exits from `refreshGitStatus` route through here, including the
    /// early return that *clears* the status for a non-git path: a stale clear
    /// blanks the git segments of a session that does have them, which is as
    /// wrong as a stale write and previously had no coverage.
    ///
    /// Split out from the read so the guard can be tested without racing the
    /// scheduler. See `applySessionContext(_:readFor:)` for why that matters.
    func applyGitStatus(_ status: GitStatusInfo?, readFor sessionId: UUID) {
        guard activeSessionId == sessionId else { return }
        activeGitStatus = status
    }

    /// Reads the active session's newest Claude turn for the status bar.
    ///
    /// Keyed strictly on `claudeSessionId`, never on "newest transcript in this
    /// directory" -- that fallback would report a `claude` run the user started
    /// outside Canopy in the same cwd, which is the trap TranscriptSheet
    /// documents.
    func refreshActiveSessionContext() async {
        guard let session = activeSession,
              let claudeSessionId = session.agentSessionId else {
            activeSessionContext = nil
            return
        }
        let sessionId = session.id
        let path = ClaudeTranscriptLoader.sessionFilePath(
            workingDirectory: session.workingDirectory,
            sessionId: claudeSessionId
        )

        // Off the main actor: this runs on a timer and touches the filesystem,
        // and the terminal shares this actor.
        let context = await Task.detached {
            SessionCostService.lastTurnContext(path: path)
        }.value

        applySessionContext(context, readFor: sessionId, transcript: claudeSessionId)
    }

    /// Publishes a context that was read for `sessionId`, unless the user has
    /// switched sessions in the meantime -- issue #28 was this exact race in
    /// the git maps, one session's numbers landing under another's name.
    ///
    /// Split out from the read so the guard can be tested without racing the
    /// scheduler. Driving it through `refreshActiveSessionContext` means
    /// arranging for a tab switch to land inside a file read, which is a
    /// contest between a microsecond of I/O and a single assignment; the test
    /// for it passed locally, failed under CI load, and was then broken
    /// outright by making the read faster. A named seam is deterministic.
    func applySessionContext(
        _ context: SessionContext?,
        readFor sessionId: UUID,
        transcript claudeSessionId: String
    ) {
        // Two things can change underneath a read, and the guard has to cover
        // both. A tab switch is the obvious one. The other is the transcript
        // itself: `/clear` re-keys the conversation while the tab's UUID stays
        // exactly the same, so a read still in flight against the pre-clear
        // file would sail through an activeSessionId check and republish the
        // dead conversation's numbers over the reset.
        guard activeSessionId == sessionId,
              sessions.first(where: { $0.id == sessionId })?.agentSessionId == claudeSessionId
        else { return }

        activeSessionContext = context
    }

    /// Refreshes diff stats and commits-ahead for all sessions (sidebar indicators).
    func refreshAllSessionDiffStats() async {
        for session in sessions {
            let path = session.workingDirectory
            guard await git.isGitRepo(path: path) else {
                sessionDiffStats.removeValue(forKey: session.id)
                sessionCommitsAhead.removeValue(forKey: session.id)
                continue
            }
            let diff = await git.diffStat(repoPath: path)
            let ahead = await git.commitsAhead(repoPath: path)
            // The session may have been closed during the awaits above --
            // writing then would resurrect its entries permanently.
            guard sessions.contains(where: { $0.id == session.id }) else { continue }
            if let diff {
                sessionDiffStats[session.id] = diff
            } else {
                sessionDiffStats.removeValue(forKey: session.id)
            }
            if let ahead, ahead > 0 {
                sessionCommitsAhead[session.id] = ahead
            } else {
                sessionCommitsAhead.removeValue(forKey: session.id)
            }
        }
    }

    /// Refreshes PR counts for all sessions by fetching once per unique repo.
    /// Uses git-common-dir to dedupe worktrees sharing the same underlying repo.
    private var lastSessionPRRefresh: Date = .distantPast

    func refreshAllSessionPRCounts(force: Bool = false) async {
        guard force || Date().timeIntervalSince(lastSessionPRRefresh) > 60 else { return }
        lastSessionPRRefresh = Date()

        // Group sessions by common git dir (dedupes worktrees from same repo)
        var repoSessions: [String: [(UUID, String?)]] = [:]
        for session in sessions {
            let path = session.workingDirectory
            guard await git.isGitRepo(path: path) else { continue }
            let commonDir = (try? await git.gitCommonDir(path: path)) ?? path
            var branch = session.branchName
            if branch == nil {
                branch = try? await git.currentBranch(repoPath: path)
            }
            repoSessions[commonDir, default: []].append((session.id, branch))
        }

        // Rebuild from scratch to clear stale entries
        var updatedPRCount: [UUID: Int] = [:]
        for (_, sessionsInRepo) in repoSessions {
            // Use the first session's path to run gh (any worktree will do)
            guard let firstSessionId = sessionsInRepo.first?.0,
                  let firstSession = sessions.first(where: { $0.id == firstSessionId }) else { continue }
            let allPRs = await git.openPRs(repoPath: firstSession.workingDirectory, branch: nil)
            for (sessionId, branch) in sessionsInRepo {
                guard let branch = branch else { continue }
                let count = allPRs.filter { $0.headBranch == branch }.count
                if count > 0 {
                    updatedPRCount[sessionId] = count
                }
            }
        }
        sessionPRCount = updatedPRCount
    }

    /// Starts periodic git status polling for all sessions.
    func startGitStatusPolling() {
        gitPollTask?.cancel()
        gitPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshGitStatus()
                await self.refreshActiveSessionContext()
                await self.refreshAllSessionDiffStats()
                await self.refreshAllSessionPRCounts()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// Stops git status polling.
    func stopGitStatusPolling() {
        gitPollTask?.cancel()
        gitPollTask = nil
    }

    /// Terminates every live terminal session's shell + claude child. Called on
    /// app quit so spawned processes (and any running, paid Claude agent) do not
    /// outlive the app, relying solely on the kernel's SIGHUP to reap them.
    func stopAllSessions() {
        for session in terminalSessions.values { session.stop() }
        for session in splitTerminalSessions.values { session.stop() }
    }

    // MARK: - Update Checking

    /// Called at launch — only fetches if the user has the setting enabled
    /// and we haven't checked in the last 24 hours.
    func checkForUpdatesIfNeeded() async {
        guard settings.checkForUpdatesOnLaunch else { return }
        if let last = UserDefaults.standard.object(forKey: lastUpdateCheckKey) as? Date,
           Date().timeIntervalSince(last) < updateCheckInterval {
            return
        }
        await checkForUpdatesNow()
    }

    /// Manually-triggered or rate-limit-bypassing update check.
    func checkForUpdatesNow() async {
        updateStatus = .checking
        do {
            let release = try await UpdateChecker.fetchLatest()
            UserDefaults.standard.set(Date(), forKey: lastUpdateCheckKey)
            switch UpdateChecker.compareSemver(BuildInfo.version, release.tagName) {
            case .orderedAscending:
                let displayVersion = release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
                updateStatus = .available(version: displayVersion, url: release.htmlUrl)
                if !NSApp.isActive {
                    NotificationService.shared.postUpdateAvailable(version: displayVersion)
                }
            case .orderedSame, .orderedDescending:
                updateStatus = .upToDate
            }
        } catch {
            updateStatus = .failed(error.localizedDescription)
        }
    }

    // MARK: - Split Terminal

    func isSplitOpen(for sessionId: UUID) -> Bool {
        splitSessionIds.contains(sessionId)
    }

    func toggleSplitTerminal(for sessionId: UUID) {
        if splitSessionIds.contains(sessionId) {
            closeSplitTerminal(for: sessionId)
        } else {
            guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
            let ts = TerminalSession(id: session.id, workingDirectory: session.workingDirectory, disableAltScreen: settings.disableAltScreen)
            ts.onProcessExit = { [weak self] id in
                self?.closeSplitTerminal(for: id)
            }
            splitTerminalSessions[session.id] = ts
            splitSessionIds.insert(sessionId)
        }
    }

    private func closeSplitTerminal(for sessionId: UUID) {
        splitTerminalSessions[sessionId]?.stop()
        splitTerminalSessions.removeValue(forKey: sessionId)
        splitSessionIds.remove(sessionId)
    }

    /// Shows a directory picker then creates a session in the chosen directory.
    func createSessionWithPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose working directory for the new session"
        panel.prompt = "Open"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.createSession(directory: url.path)
            }
        }
    }

    /// Creates a plain session in the given directory.
    /// Auto-names tabs as "reponame-branchname" when inside a git repo.
    func createSession(name: String? = nil, directory: String? = nil) {
        let workDir = directory ?? FileManager.default.homeDirectoryForCurrentUser.path
        let index = sessions.count + 1

        let finalName: String
        if let name = name {
            finalName = name
        } else {
            finalName = "Session \(index)"
        }

        let session = SessionInfo(name: finalName, workingDirectory: workDir, agent: settings.defaultAgent)
        withAnimation(.easeOut(duration: 0.25)) {
            if tabSortMode == .manual {
                sessions.append(session)
            } else {
                sessions.append(session)
                sessions = orderedSessions
            }
        }
        activeSessionId = session.id
        saveSessions()

        // Auto-detect git repo name and branch for the tab name
        if name == nil {
            Task {
                if let autoName = await Self.gitTabName(for: workDir, git: git) {
                    renameSession(id: session.id, to: autoName)
                }
            }
        }
    }

    /// Derives a "reponame-branchname" tab name from a directory, or nil if not a git repo.
    private static func gitTabName(for directory: String, git: GitService) async -> String? {
        guard await git.isGitRepo(path: directory) else { return nil }
        guard let root = try? await git.repoRoot(path: directory) else { return nil }
        guard let branch = try? await git.currentBranch(repoPath: directory) else { return nil }
        let repoName = (root as NSString).lastPathComponent
        return "\(repoName)-\(branch)"
    }

    /// Creates a session backed by a git worktree.
    /// This is the key Phase 2 feature:
    /// 1. Creates a worktree with a new branch
    /// 2. Copies .env and config files from the main repo
    /// 3. Creates symlinks for heavy directories
    /// 4. Runs setup commands
    /// 5. Launches a terminal session in the worktree
    /// Creates a session in an existing worktree directory (no git worktree
    /// add), resuming the most recent Claude session found for it.
    /// `agent`, `sandboxBackend` and `agentFlags` nil = inherit project/global,
    /// like everywhere else. For flags, nil ("inherit") and "" ("no flags")
    /// are deliberately different values.
    func openWorktreeSession(project: Project, worktreePath: String, branch: String?, agent: AgentKind? = nil, agentFlags: String? = nil, sandboxBackend: SandboxBackend? = nil) {
        let agent = agent ?? project.agent ?? settings.defaultAgent
        let sessionId = agent == .claude ? ClaudeSessionFinder.findLatestSessionId(for: worktreePath) : nil
        let session = SessionInfo(
            name: branch ?? "session",
            workingDirectory: worktreePath,
            projectId: project.id,
            branchName: branch,
            worktreePath: worktreePath,
            agent: agent,
            agentSessionId: sessionId,
            agentFlags: agentFlags,
            sandboxBackend: sandboxBackend
        )
        sessions.append(session)
        saveSessions()
    }

    /// Resolves the sandbox backend for a session:
    /// session override → project override → global setting.
    func sandboxBackend(for session: SessionInfo) -> SandboxBackend {
        if let override = session.sandboxBackend {
            return override
        }
        if let project = projects.first(where: { $0.id == session.projectId }) {
            return project.resolvedSandboxBackend(globalSettings: settings)
        }
        return settings.sandboxBackend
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

    func claudeCommand(for session: SessionInfo) -> String {
        let project = projects.first { $0.id == session.projectId }
        let extraMounts = extraMountPaths(for: session)
        return sandboxBackend(for: session).claudeCommand(
            claudeFlags: effectiveClaudeFlags(for: session),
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
        case .off, .claudeNative:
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
    /// This lived inside a SwiftUI `.onAppear`, where it could not be tested.
    /// It also carries three rules that are easy to get wrong:
    ///
    /// 1. `--session-id` and `--resume` are mutually exclusive absent
    ///    `--fork-session`, so exactly one is emitted.
    /// 2. Reusing a session ID in the same project directory aborts the CLI
    ///    ("Session ID <id> is already in use"). An app restart re-runs this
    ///    path with the same persisted `SessionInfo.id`, so once an id is
    ///    known the flags must swap to `--resume`.
    /// 3. `claudeSessionId` is decoded straight from sessions.json and gets
    ///    interpolated into a shell command. The discovery path validates it
    ///    as a UUID; this one must too, or a junk value reaches the shell.
    ///
    /// The id is seeded from `SessionInfo.id` -- already a stable persisted
    /// per-tab UUID -- so there is no new Codable field and no migration.
    /// Uniqueness is scoped per project directory, so reuse across worktrees
    /// is a non-issue.
    func claudeLaunchCommand(for session: SessionInfo) -> (command: String, assignedId: String?) {
        var command = claudeCommand(for: session)
        let backend = sandboxBackend(for: session)
        var assignedId: String?

        // Skipped for sbx -- its session files live inside the microVM, where
        // `transcriptExists` cannot see them.
        // The Apple container backend mounts ~/.claude from the host.
        if backend.supportsResume {
            if let existing = session.agentSessionId, UUID(uuidString: existing) != nil,
               Self.transcriptExists(for: session, claudeSessionId: existing) {
                command += " --resume \(existing)"
            } else {
                if let junk = session.agentSessionId {
                    NSLog("Canopy: discarding unusable claudeSessionId %@ for session %@",
                          junk, session.id.uuidString)
                }
                // Seeded from SessionInfo.id so no new Codable field is
                // needed -- but only while that id is still free. If its
                // transcript already exists (an earlier launch used it, and
                // the persisted id has since moved on) reusing it would abort
                // with "Session ID ... is already in use".
                let seed = session.id.uuidString
                let fresh = Self.transcriptExists(for: session, claudeSessionId: seed)
                    ? UUID().uuidString
                    : seed
                command += " --session-id \(fresh)"
                assignedId = fresh
            }
        }

        if let nameFlag = session.claudeNameFlag {
            command += " \(nameFlag)"
        }
        return (command, assignedId)
    }

    /// Whether the transcript an id names actually exists on disk.
    ///
    /// `claude --resume <unknown-id>` prints "No conversation found with
    /// session ID: <id>" and exits, so the tab never starts claude at all.
    /// Canopy can bank an unusable id by its own hand: the id is persisted
    /// before the command is sent, but a failed sandbox preflight echoes a
    /// warning INSTEAD of running claude, so nothing ever creates the session.
    /// Mirrors the check TranscriptSheet.computeJSONLPath already makes.
    private static func transcriptExists(for session: SessionInfo, claudeSessionId: String) -> Bool {
        FileManager.default.fileExists(atPath: ClaudeTranscriptLoader.sessionFilePath(
            workingDirectory: session.workingDirectory,
            sessionId: claudeSessionId
        ))
    }

    /// Records an assigned Claude session ID. Must be called before the
    /// command is actually sent: a crash in between would otherwise leave a
    /// session file on disk that the next launch collides with.
    func assignClaudeSessionId(_ claudeSessionId: String, to sessionId: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }),
              sessions[index].agentSessionId != claudeSessionId else { return }
        sessions[index].agentSessionId = claudeSessionId
        saveSessions()

        // The status bar reads the transcript this id names, and the id is
        // followed as soon as the terminal goes quiet while the segment
        // refreshes every 10 s. Without this the bar would keep showing the *previous*
        // conversation's numbers for up to ten more seconds after a `/clear` --
        // the exact stale reading the segment exists to avoid. Dropping it
        // synchronously makes the worst case a briefly absent segment rather
        // than a confidently wrong one.
        if sessionId == activeSessionId {
            activeSessionContext = nil
            Task { await refreshActiveSessionContext() }
        }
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

    func createWorktreeSession(
        project: Project,
        branchName: String,
        baseBranch: String,
        agent: AgentKind? = nil,
        agentFlags: String? = nil,
        sandboxBackend: SandboxBackend? = nil
    ) async throws {
        worktreeSetupInProgress = true
        worktreeSetupStatus = "Creating worktree..."

        let baseDir = project.resolvedWorktreeBaseDir
        let worktreePath = (baseDir as NSString).appendingPathComponent(
            branchName.replacingOccurrences(of: "/", with: "-")
        )

        do {
            // Create parent directory if needed
            try FileManager.default.createDirectory(
                atPath: baseDir,
                withIntermediateDirectories: true
            )
            // 1. Create the git worktree
            try await git.createWorktree(
                repoPath: project.repositoryPath,
                worktreePath: worktreePath,
                branch: branchName,
                baseBranch: baseBranch,
                createBranch: true
            )

            // 2. Copy config files (.env, etc.)
            if !project.filesToCopy.isEmpty {
                worktreeSetupStatus = "Copying config files..."
                try GitService.copyFiles(
                    from: project.repositoryPath,
                    to: worktreePath,
                    paths: project.filesToCopy
                )
            }

            // 3. Create symlinks (node_modules, .venv, etc.)
            if !project.symlinkPaths.isEmpty {
                worktreeSetupStatus = "Creating symlinks..."
                try GitService.createSymlinks(
                    from: project.repositoryPath,
                    to: worktreePath,
                    paths: project.symlinkPaths
                )
            }

            // 4. Run setup commands
            for command in project.setupCommands {
                worktreeSetupStatus = "Running: \(command)..."
                try await GitService.runSetupCommand(command, in: worktreePath)
            }

            // 5. Create the session
            worktreeSetupStatus = nil
            worktreeSetupInProgress = false

            let repoName = (project.repositoryPath as NSString).lastPathComponent
            let session = SessionInfo(
                name: "\(repoName)-\(branchName)",
                workingDirectory: worktreePath,
                projectId: project.id,
                branchName: branchName,
                worktreePath: worktreePath,
                agent: agent ?? project.agent ?? settings.defaultAgent,
                agentFlags: agentFlags,
                baseBranch: baseBranch,
                sandboxBackend: sandboxBackend
            )
            withAnimation(.easeOut(duration: 0.25)) {
                if tabSortMode == .manual {
                    sessions.append(session)
                } else {
                    sessions.append(session)
                    sessions = orderedSessions
                }
                activeSessionId = session.id
            }
            saveSessions()

        } catch {
            worktreeSetupInProgress = false
            worktreeSetupStatus = nil
            throw error
        }
    }

    func closeSession(id: UUID, force: Bool = false) {
        let session = sessions.first { $0.id == id }

        // If the session is running and confirmation is required, ask first
        if !force && settings.confirmBeforeClosing && session != nil {
            pendingCloseSessionId = id
            showCloseConfirmation = true
            return
        }

        performCloseSession(id: id)
    }

    func performCloseSession(id: UUID) {
        // The session goes first. Its terminal would be made again by any redraw
        // that still finds the session, and `withAnimation` forces one.
        withAnimation(.easeOut(duration: 0.25)) {
            sessions.removeAll { $0.id == id }
            if activeSessionId == id {
                activeSessionId = sessions.last?.id
            }
        }
        terminalSessions[id]?.stop()
        terminalSessions.removeValue(forKey: id)
        closeSplitTerminal(for: id)
        sessionDiffStats.removeValue(forKey: id)
        sessionCommitsAhead.removeValue(forKey: id)
        sessionPRCount.removeValue(forKey: id)
        pendingCloseSessionId = nil
        saveSessions()
    }

    func renameSession(id: UUID, to newName: String) {
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            sessions[index].name = newName
        }
        saveSessions()
    }

    /// Reorders sessions within a project by moving items at the given offsets to a new position.
    /// `source` and `destination` are indices relative to the project's filtered session list.
    func moveSessionsInProject(_ projectId: UUID, from source: IndexSet, to destination: Int) {
        var projectSessions = sessions.filter { $0.projectId == projectId }
        projectSessions.move(fromOffsets: source, toOffset: destination)

        var result: [SessionInfo] = []
        var projectIndex = 0
        for session in sessions {
            if session.projectId == projectId {
                result.append(projectSessions[projectIndex])
                projectIndex += 1
            } else {
                result.append(session)
            }
        }
        sessions = result
    }

    /// Reorders plain (non-project) sessions (sidebar .onMove).
    /// `source`/`destination` are indices into the FILTERED plain-session
    /// list -- applying them to the full array moved arbitrary other
    /// sessions when project sessions interleave.
    func movePlainSessions(from source: IndexSet, to destination: Int) {
        var plain = sessions.filter { $0.projectId == nil }
        plain.move(fromOffsets: source, toOffset: destination)

        var result: [SessionInfo] = []
        var plainIndex = 0
        for session in sessions {
            if session.projectId == nil {
                result.append(plain[plainIndex])
                plainIndex += 1
            } else {
                result.append(session)
            }
        }
        sessions = result
        tabSortMode = .manual
    }

    /// Swaps two sessions by ID (for tab bar drag-and-drop).
    func swapSessions(_ idA: UUID, _ idB: UUID) {
        guard let indexA = sessions.firstIndex(where: { $0.id == idA }),
              let indexB = sessions.firstIndex(where: { $0.id == idB }),
              indexA != indexB else { return }
        sessions.swapAt(indexA, indexB)
        tabSortMode = .manual
    }

    // MARK: - Project Management

    func addProject(_ project: Project) {
        // Prevent duplicates by repo path
        guard !projects.contains(where: { $0.repositoryPath == project.repositoryPath }) else { return }
        var newProject = project
        if newProject.colorIndex == nil {
            newProject.colorIndex = ProjectColor.nextIndex(
                existingIndices: projects.compactMap(\.colorIndex)
            )
        }
        projects.append(newProject)
        expandedProjects.insert(newProject.id)
        saveProjects()
    }

    /// Returns a Binding<Bool> for a project's expanded/collapsed state in the sidebar.
    func projectExpandedBinding(for projectId: UUID) -> Binding<Bool> {
        Binding(
            get: { self.expandedProjects.contains(projectId) },
            set: { isExpanded in
                if isExpanded {
                    self.expandedProjects.insert(projectId)
                } else {
                    self.expandedProjects.remove(projectId)
                }
            }
        )
    }

    func removeProject(id: UUID) {
        projects.removeAll { $0.id == id }
        saveProjects()
    }

    func updateProject(_ project: Project) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
            saveProjects()
        }
    }

    // MARK: - Persistence

    private var sessionsFile: StateFile<LossyArray<SessionInfo>> { StateFile("sessions", label: "tabs", configDir: configDir) }
    private var projectsFile: StateFile<LossyArray<Project>> { StateFile("projects", label: "projects", configDir: configDir) }
    private var promptsFile: StateFile<LossyArray<SavedPrompt>> { StateFile("prompts", label: "prompts", configDir: configDir) }
    private var settingsFile: StateFile<CanopySettings> { StateFile("settings", label: "settings", configDir: configDir) }

    /// Shown to the user when settings cannot be written.
    var settingsFilePath: String { settingsFile.path }

    /// Nil when nothing was saved yet.
    private func load<Value>(_ file: StateFile<Value>) -> Value? {
        unreadableFiles.remove(file.path)
        switch file.load() {
        case .none:
            return nil
        case .value(let value):
            return value
        case .recovered(let value, let copy):
            report("Some of your \(file.label) could not be read. The damaged file is kept at \(copy).")
            return value
        case .failed(let reason):
            unreadableFiles.insert(file.path)
            report("Canopy could not read your \(file.label), and won't save changes to them until it can. \(reason)")
            return .afterLosingEverything
        }
    }

    @discardableResult
    private func save<Value>(_ value: Value, to file: StateFile<Value>) -> Bool {
        guard !unreadableFiles.contains(file.path) else { return false }
        let problem = "Canopy could not save your \(file.label)."
        do {
            try file.save(value)
            stateProblem = stateProblem?.components(separatedBy: "\n").filter { !$0.hasPrefix(problem) }.joined(separator: "\n")
            if stateProblem?.isEmpty == true { stateProblem = nil }
            return true
        } catch {
            NSLog("Canopy: failed to write %@ (%@)", file.path, "\(error)")
            report("\(problem) \(error.localizedDescription)")
            return false
        }
    }

    private func report(_ problem: String) {
        let known = stateProblem?.components(separatedBy: "\n") ?? []
        guard !known.contains(problem) else { return }
        stateProblem = (known + [problem]).joined(separator: "\n")
    }

    /// Returns false when the settings could not be written, and then changes
    /// nothing: someone who picked a sandbox must not find out at the next
    /// launch that it was never saved.
    func saveSettings(_ new: CanopySettings) -> Bool {
        guard save(new, to: settingsFile) else { return false }
        settings = new
        return true
    }

    func loadPrompts() {
        if let saved = load(promptsFile) { prompts = saved.elements }
    }

    func savePrompts() {
        save(LossyArray(prompts), to: promptsFile)
    }

    func sendPrompt(_ prompt: SavedPrompt, to session: SessionInfo) {
        let project = projects.first(where: { $0.id == session.projectId })
        let dir = (session.workingDirectory as NSString).lastPathComponent
        let resolved = resolvePrompt(
            prompt.body,
            branchName: session.branchName,
            projectName: project?.name,
            dir: dir
        )
        terminalSessions[session.id]?.sendCommand(resolved)
    }

    /// Finds a live session whose worktree is the same on-disk location as
    /// `worktreePath`, comparing with symlink-resolving `GitService.samePath`.
    /// git reports the resolved `/private/...` form while a stored worktree path
    /// may keep the raw spelling (`/tmp`), so a raw `==` would miss it and leak
    /// the session — a tab left running over a deleted worktree (the same path
    /// divergence PR #32 fixed for `isMainWorktree`).
    func session(forWorktreePath worktreePath: String) -> SessionInfo? {
        sessions.first { $0.worktreePath.map { GitService.samePath($0, worktreePath) } ?? false }
    }

    func saveSessions() {
        guard !isTerminating else { return }
        save(LossyArray(sessions), to: sessionsFile)
    }

    /// Save sessions and mark as terminating so cleanup doesn't overwrite the file.
    func saveSessionsBeforeTermination() {
        // Quitting before the tabs were loaded must not save "no tabs".
        if didLoadSessions || !sessions.isEmpty { saveSessions() }
        isTerminating = true
    }

    func loadSessions() {
        didLoadSessions = true
        guard var decoded = load(sessionsFile)?.elements else { return }
        // Fill in missing Claude session IDs from disk -- never overwrite one
        // we already have. An established id is user data: the newest-mtime
        // heuristic cannot tell which conversation belongs to which tab, so an
        // unrelated `claude` run in the same directory would otherwise hijack
        // the tab and get `--resume`d into on the next launch.
        for i in decoded.indices where decoded[i].agent == .claude && decoded[i].agentSessionId == nil {
            decoded[i].agentSessionId = ClaudeSessionFinder.findLatestSessionId(
                for: decoded[i].workingDirectory
            )
        }
        sessions = decoded
        activeSessionId = sessions.first?.id
    }

    func loadProjects() {
        guard let decoded = load(projectsFile)?.elements else { return }

        projects = decoded
        // Auto-assign colors to projects that predate the color system
        var needsSave = false
        for i in projects.indices where projects[i].colorIndex == nil {
            projects[i].colorIndex = ProjectColor.nextIndex(
                existingIndices: projects.compactMap(\.colorIndex)
            )
            needsSave = true
        }
        if needsSave { saveProjects() }
        // Auto-expand all projects on load
        expandedProjects = Set(decoded.map(\.id))
    }

    private func saveProjects() {
        save(LossyArray(projects), to: projectsFile)
    }

    // MARK: - Activity Data Pre-loading

    /// Indexes all Claude Code JSONL files in the background at startup.
    func preloadActivityData() {
        activityIndexing = true
        Task.detached(priority: .utility) {
            let result = ActivityDataService.loadData()
            await MainActor.run {
                self.cachedActivityResult = result
                self.activityIndexing = false
            }
        }
    }
}

/// Info about a session. Optionally linked to a project and worktree.
struct SessionInfo: Identifiable, Codable {
    let id: UUID
    var name: String
    let workingDirectory: String
    let createdAt: Date

    // Phase 2: worktree-backed session info
    var projectId: UUID?
    var branchName: String?
    var worktreePath: String?

    var isWorktreeSession: Bool { worktreePath != nil }

    /// A shell-safe Claude Code display-name flag for worktree sessions.
    /// Plain sessions start with generic names that may be renamed
    /// asynchronously, so passing those names would race the rename.
    /// A branch is required too: `openWorktreeSession` names detached-HEAD
    /// worktrees the literal "session", and labelling every one of them
    /// identically in the /resume picker is worse than letting Claude
    /// generate its own name.
    var claudeNameFlag: String? {
        guard isWorktreeSession, branchName != nil,
              let sanitized = Self.sanitizedClaudeName(name) else { return nil }
        return "--name \(SandboxBackend.shellSingleQuoted(sanitized))"
    }

    /// Removes terminal control characters, normalizes whitespace, and keeps
    /// Claude's display name compact. Shell quoting happens only after this
    /// validation step.
    static func sanitizedClaudeName(_ name: String) -> String? {
        // Whitespace controls (\n, \t, \r) are separators: map them to a space
        // so the collapse below keeps word boundaries. Dropping them outright
        // welds words together ("line\nbreak" -> "linebreak"). Other controls
        // carry no width and are removed.
        let scalars = name.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return " " }
            if CharacterSet.controlCharacters.contains(scalar) { return nil }
            return scalar
        }
        let collapsed = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let sanitized = String(collapsed.prefix(64))
        return sanitized.isEmpty ? nil : sanitized
    }

    /// The agent this session runs. Chosen when it is created, so a change of
    /// default never turns an existing tab into another agent.
    var agent: AgentKind

    /// The agent's own id for the conversation this tab is on. When it still
    /// exists, the next launch resumes it.
    var agentSessionId: String?

    /// Per-session sandbox override chosen at creation time.
    /// nil = inherit the project/global setting.
    var sandboxChoice: SandboxChoice?

    var sandboxBackend: SandboxBackend? {
        get { sandboxChoice?.backend }
        set { sandboxChoice = newValue.map { SandboxChoice($0) } }
    }

    /// Set when the saved sandbox is not one this version can run.
    var unknownSandbox: String? { sandboxChoice?.unknownName }

    private enum CodingKeys: String, CodingKey {
        case id, name, workingDirectory, createdAt, projectId, branchName, worktreePath
        case agent, agentSessionId, agentFlags, baseBranch
        case sandboxChoice = "sandboxBackend"
    }

    /// Names from when every session ran Claude. Decode-only.
    private enum LegacyCodingKeys: String, CodingKey {
        case claudeSessionId, claudeFlags
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        workingDirectory = try container.decode(String.self, forKey: .workingDirectory)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        projectId = try container.decodeIfPresent(UUID.self, forKey: .projectId)
        branchName = try container.decodeIfPresent(String.self, forKey: .branchName)
        worktreePath = try container.decodeIfPresent(String.self, forKey: .worktreePath)
        agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent) ?? .claude
        agentSessionId = try container.decodeIfPresent(String.self, forKey: .agentSessionId)
            ?? legacy.decodeIfPresent(String.self, forKey: .claudeSessionId)
        agentFlags = try container.decodeIfPresent(String.self, forKey: .agentFlags)
            ?? legacy.decodeIfPresent(String.self, forKey: .claudeFlags)
        baseBranch = try container.decodeIfPresent(String.self, forKey: .baseBranch)
        sandboxChoice = try container.decodeIfPresent(SandboxChoice.self, forKey: .sandboxChoice)
    }

    /// Per-session flags for the agent chosen at creation time, mirroring the
    /// sandbox override's session → project → global chain.
    ///
    /// nil (inherit) and "" (explicitly no flags) are DIFFERENT: collapsing
    /// them with `?? ""` reintroduces the bug ClaudeOverrideDefaults exists to
    /// prevent, where a seeded value silently becomes an override.
    var agentFlags: String?

    /// The branch this session's worktree was created from.
    var baseBranch: String?

    init(
        id: UUID = UUID(),
        name: String,
        workingDirectory: String,
        projectId: UUID? = nil,
        branchName: String? = nil,
        worktreePath: String? = nil,
        agent: AgentKind = .claude,
        agentSessionId: String? = nil,
        agentFlags: String? = nil,
        baseBranch: String? = nil,
        sandboxBackend: SandboxBackend? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.workingDirectory = workingDirectory
        self.projectId = projectId
        self.branchName = branchName
        self.worktreePath = worktreePath
        self.agent = agent
        self.agentSessionId = agentSessionId
        self.agentFlags = agentFlags
        self.baseBranch = baseBranch
        self.sandboxChoice = sandboxBackend.map { SandboxChoice($0) }
        self.createdAt = createdAt
    }
}
