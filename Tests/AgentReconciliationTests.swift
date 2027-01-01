import Testing
import Foundation
@testable import Canopy

/// Learning which conversation each tab is running from `claude agents --json`.
///
/// What a session is *doing* comes from the terminal instead; see
/// `LiveStatusTests`. Nothing here spawns a subprocess: tests pass fixture
/// arrays, or replace `fetchClaudeAgents`.
@Suite("Agent reconciliation")
@MainActor
struct AgentReconciliationTests {

    private func makeState() -> AppState {
        let state = AppState(configDir: NSTemporaryDirectory() + "canopy-test-\(UUID().uuidString)")
        state.settings.sandboxBackend = .off
        // These tests only assert on persisted ids, never on delivery.
        state.settings.notifyOnFinish = false
        state.settings.notifyOnNeedsInput = false
        return state
    }

    /// A session with a live TerminalSession, as the app would have.
    @discardableResult
    private func addSession(
        to state: AppState,
        dir: String,
        backend: SandboxBackend? = nil,
        agentSessionId: String? = nil
    ) -> SessionInfo {
        let session = SessionInfo(
            name: "s", workingDirectory: dir,
            agentSessionId: agentSessionId,
            sandboxBackend: backend
        )
        state.sessions.append(session)
        _ = state.terminalSession(for: session)
        return session
    }

    private func agent(
        cwd: String, sessionId: String = UUID().uuidString,
        startedAt: Date = Date().addingTimeInterval(60),
        pid: Int? = nil
    ) -> ClaudeAgent {
        ClaudeAgent(
            cwd: cwd, sessionId: sessionId,
            startedAt: startedAt.timeIntervalSince1970 * 1000,
            pid: pid
        )
    }

    // MARK: - Identity adoption

    /// The reason this exists: createWorktreeSession builds a session with no
    /// agentSessionId, so the transcript viewer and token counts were dead
    /// for exactly the sessions Canopy creates.
    @Test func adoptsLiveSessionIdForSessionCreatedWithoutOne() {
        let state = makeState()
        let session = addSession(to: state, dir: "/tmp/wt-a")
        let live = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-a", sessionId: live)])

        #expect(state.sessions[0].agentSessionId == live)
        #expect(session.agentSessionId == nil) // the local copy is stale, by design
    }

    /// A claude the user has had running in that worktree since yesterday is
    /// not this tab's conversation.
    @Test func doesNotAdoptAgentStartedBeforeTheTabOpened() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-b")

        state.adoptClaudeIdentities([agent(
            cwd: "/tmp/wt-b",
            startedAt: Date().addingTimeInterval(-86400)
        )])

        #expect(state.sessions[0].agentSessionId == nil)
    }

    @Test func doesNotAdoptWhenAmbiguous() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-c")

        state.adoptClaudeIdentities([
            agent(cwd: "/tmp/wt-c", sessionId: "a"),
            agent(cwd: "/tmp/wt-c", sessionId: "b"),
        ])

        #expect(state.sessions[0].agentSessionId == nil)
    }

    // MARK: - Sandbox gate

    /// The executable form of the degradation matrix. Both cases use a
    /// MATCHING cwd, so only the backend gate can be what stops them.
    @Test(arguments: [SandboxBackend.dockerSbx, .appleContainer])
    func sandboxedSessionIgnoresAgentData(_ backend: SandboxBackend) {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-sbx", backend: backend)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-sbx")])

        #expect(state.sessions[0].agentSessionId == nil)
    }

    // MARK: - Persistence

    /// saveSessions does an atomic file write, and the same id is reported
    /// again every time a terminal goes quiet.
    @Test func persistsOnlyWhenSessionIdChanges() {
        let state = makeState()
        let known = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-l", agentSessionId: known)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-l", sessionId: known)])
        #expect(state.sessions[0].agentSessionId == known)
    }

    // MARK: - Review findings

    /// .claudeNative runs claude as an ordinary host process -- Seatbelt
    /// confines Bash, not the process's registry entry. Gating literally on
    /// .off silently removed the whole feature from this backend.
    @Test func claudeNativeSessionIsReconciled() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-r", backend: .claudeNative)
        let live = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-r", sessionId: live)])

        #expect(state.sessions[0].agentSessionId == live)
    }

    /// An established id is user data -- the principle loadSessions was
    /// hardened around. Replacing it here would reintroduce the same hijack:
    /// the tab's claude exits, the user runs a plain `claude` in that
    /// worktree, and Canopy --resumes into a stranger's conversation.
    @Test func doesNotReplaceAnEstablishedSessionId() {
        let state = makeState()
        let owned = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-s", agentSessionId: owned)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-s", sessionId: "stranger")])

        #expect(state.sessions[0].agentSessionId == owned)
    }


    // MARK: - Re-keyed sessions (/clear)

    /// `/clear` does not restart claude -- it re-keys the running process and
    /// starts a fresh transcript. Verified on a live session: `ps` shows one
    /// process, started 21:44:42, launched as `--resume 0cd83df7...`, while
    /// `claude agents --json` reports that same pid under a *different*
    /// sessionId. Canopy kept the pre-clear id, so the status bar, the
    /// transcript sheet and the token counts all read a file that would never
    /// change again -- and the next launch would `--resume` the conversation
    /// the user had just cleared.
    @Test func adoptsAReKeyedIdFromTheSameProcess() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-clear")
        let startedAt = Date().addingTimeInterval(60)
        let before = UUID().uuidString
        let afterClear = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-clear", sessionId: before, startedAt: startedAt, pid: 4242)])
        #expect(state.sessions[0].agentSessionId == before)

        // Same process, new conversation.
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-clear", sessionId: afterClear, startedAt: startedAt, pid: 4242)])

        #expect(state.sessions[0].agentSessionId == afterClear)
    }

    /// The hijack this relaxation must not reopen: the tab's claude exits, the
    /// user runs a plain `claude` in the same worktree, and Canopy adopts a
    /// stranger's conversation. A different process is not ours, whatever id
    /// it reports.
    @Test func doesNotAdoptAReKeyedIdFromADifferentProcess() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-hijack")
        let startedAt = Date().addingTimeInterval(60)
        let owned = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-hijack", sessionId: owned, startedAt: startedAt, pid: 4242)])

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-hijack", sessionId: "stranger", startedAt: startedAt, pid: 9999)])

        #expect(state.sessions[0].agentSessionId == owned)
    }

    /// pids are recycled. A matching pid with a different start time is a
    /// different process wearing a dead one's number, so the pid alone cannot
    /// carry the ownership proof.
    @Test func doesNotAdoptWhenThePidWasRecycled() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-recycled")
        let owned = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-recycled", sessionId: owned,
                                 startedAt: Date().addingTimeInterval(60), pid: 4242)])

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-recycled", sessionId: "stranger",
                                 startedAt: Date().addingTimeInterval(600), pid: 4242)])

        #expect(state.sessions[0].agentSessionId == owned)
    }

    /// A CLI that reports no pid gives no ownership proof, so the established
    /// id stands. Losing the /clear fix on an older CLI is the safe failure;
    /// adopting on cwd alone is not.
    @Test func doesNotAdoptAReKeyedIdWhenTheCliReportsNoPid() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-nopid")
        let startedAt = Date().addingTimeInterval(60)
        let owned = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-nopid", sessionId: owned, startedAt: startedAt)])

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-nopid", sessionId: "stranger", startedAt: startedAt)])

        #expect(state.sessions[0].agentSessionId == owned)
    }

    /// The case that actually happens. Canopy relaunches, `loadSessions`
    /// restores an established id, and the tab starts `claude --resume <id>`.
    /// Nothing is ever adopted, so without recording ownership here the tab
    /// would have no idea which process is its own -- and a `/clear` after a
    /// restart, which is most of them, would go unnoticed.
    @Test func followsAReKeyAfterARestoredSessionResumes() {
        let state = makeState()
        let restored = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-resumed", agentSessionId: restored)
        let startedAt = Date().addingTimeInterval(60)

        // The resumed process reports the id we already hold: ours.
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-resumed", sessionId: restored, startedAt: startedAt, pid: 4242)])
        #expect(state.sessions[0].agentSessionId == restored)

        // It then re-keys under /clear.
        let afterClear = UUID().uuidString
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-resumed", sessionId: afterClear, startedAt: startedAt, pid: 4242)])

        #expect(state.sessions[0].agentSessionId == afterClear)
    }

    /// Cleared before Canopy had asked once. Nothing recorded which process is
    /// the tab's, and without that it would stay on the old conversation for
    /// good. The one in front of the terminal is this tab's.
    @Test func followsAClearThatCameBeforeTheFirstLook() throws {
        let state = makeState()
        let session = addSession(to: state, dir: "/tmp/wt-early", agentSessionId: UUID().uuidString)
        let terminal = try #require(state.terminalSessions[session.id])
        terminal.foreground = { .program(4242) }
        let (startedAt, afterClear, later) = (Date().addingTimeInterval(60), UUID().uuidString, UUID().uuidString)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-early", sessionId: afterClear, startedAt: startedAt, pid: 4242)])
        #expect(state.sessions[0].agentSessionId == afterClear)
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-early", sessionId: later, startedAt: startedAt, pid: 4242)])
        #expect(state.sessions[0].agentSessionId == later)

        // Left behind by one that is gone, and whose number is in use again.
        terminal.adoptedClaudeProcess = nil
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-early", startedAt: Date().addingTimeInterval(-600), pid: 4242)])
        #expect(state.sessions[0].agentSessionId == later)
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-early", sessionId: later, startedAt: startedAt, pid: 4242)])

        // Another one, started by hand once the tab's own was known.
        terminal.foreground = { .program(4343) }
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-early", startedAt: startedAt, pid: 4343)])
        #expect(state.sessions[0].agentSessionId == later)
    }

    /// Claude in the same folder but another terminal, while this tab shows a
    /// shell or a Claude that has not reported yet.
    @Test(arguments: [TerminalForeground.program(4343), .shell])
    func leavesAClaudeThatIsNotInFrontOfItsTerminal(_ inFront: TerminalForeground) throws {
        let state = makeState()
        let known = UUID().uuidString
        let session = addSession(to: state, dir: "/tmp/wt-beside", agentSessionId: known)
        try #require(state.terminalSessions[session.id]).foreground = { inFront }
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-beside", startedAt: Date().addingTimeInterval(60), pid: 4242)])
        #expect(state.sessions[0].agentSessionId == known)
    }

    /// In a container the numbers are its own, and can be any.
    @Test func aContainersProcessIsNotTheOneInFront() throws {
        let state = makeState()
        let known = UUID().uuidString
        let session = addSession(to: state, dir: "/tmp/wt-box", backend: .appleContainer, agentSessionId: known)
        try #require(state.terminalSessions[session.id]).foreground = { .program(4242) }
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-box", pid: 4242)])
        #expect(state.sessions[0].agentSessionId == known)
    }

    /// Ownership is only recorded for a process that started after this tab
    /// did. A claude already running in the worktree when the tab opened is
    /// not ours to follow, even if it happens to report the id we hold.
    @Test func doesNotTakeOwnershipOfAProcessOlderThanTheTab() {
        let state = makeState()
        let restored = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-older", agentSessionId: restored)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-older", sessionId: restored,
                                 startedAt: Date().addingTimeInterval(-600), pid: 4242)])

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-older", sessionId: "stranger",
                                 startedAt: Date().addingTimeInterval(-600), pid: 4242)])

        #expect(state.sessions[0].agentSessionId == restored)
    }

    /// End to end: a tab that knows its own process keeps working when a
    /// second claude appears in the same worktree. Before, the whole tab
    /// stopped following its id.
    @Test func keepsFollowingItsOwnProcessWhenASecondClaudeAppears() {
        let state = makeState()
        addSession(to: state, dir: "/tmp/wt-two")
        let startedAt = Date().addingTimeInterval(60)
        let mine = UUID().uuidString

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-two", sessionId: mine, startedAt: startedAt, pid: 4242)])
        #expect(state.sessions[0].agentSessionId == mine)

        // A second claude shows up in the same directory, and ours re-keys.
        let afterClear = UUID().uuidString
        state.adoptClaudeIdentities([
            agent(cwd: "/tmp/wt-two", sessionId: "stranger",
                  startedAt: Date().addingTimeInterval(120), pid: 9999),
            agent(cwd: "/tmp/wt-two", sessionId: afterClear,
                  startedAt: startedAt, pid: 4242),
        ])

        #expect(state.sessions[0].agentSessionId == afterClear)
    }

    // MARK: - Container identity

    /// A container bind-mounts ~/.claude, which is the very reason the status
    /// bar can read its transcript at all, so its registry entry can be trusted
    /// for identity. Without this, a `/clear` in a container session froze the
    /// segment permanently.
    @Test func containerSessionFollowsAReKey() {
        let state = makeState()
        let assigned = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-ctr", backend: .appleContainer,
                   agentSessionId: assigned)
        let startedAt = Date().addingTimeInterval(60)

        // Canopy assigned this id with --session-id, and the container's
        // registry entry reports it back: ours.
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-ctr", sessionId: assigned, startedAt: startedAt, pid: 7)])
        #expect(state.sessions[0].agentSessionId == assigned)

        let afterClear = UUID().uuidString
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-ctr", sessionId: afterClear, startedAt: startedAt, pid: 7)])

        #expect(state.sessions[0].agentSessionId == afterClear)
    }

    /// `.dockerSbx` shares nothing of ~/.claude, so nothing about it can be
    /// believed.
    @Test func dockerSbxFollowsNothing() {
        let state = makeState()
        let assigned = UUID().uuidString
        addSession(to: state, dir: "/tmp/wt-sbx2", backend: .dockerSbx,
                   agentSessionId: assigned)
        let startedAt = Date().addingTimeInterval(60)

        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-sbx2", sessionId: assigned, startedAt: startedAt, pid: 7)])
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-sbx2", sessionId: "rekeyed", startedAt: startedAt, pid: 7)])

        #expect(state.sessions[0].agentSessionId == assigned)
    }

    // MARK: - When to ask

    /// Counts fetches, optionally taking a while over each.
    @MainActor
    private final class Registry {
        var fetches = 0
        var agents: [ClaudeAgent]? = []
        var delay: Duration = .zero

        func fetch() async -> [ClaudeAgent]? {
            fetches += 1
            try? await Task.sleep(for: delay)
            return agents
        }
    }

    private func wait(for condition: () -> Bool) async throws -> Bool {
        for _ in 0..<750 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func terminal(_ state: AppState, _ index: Int = 0) throws -> TerminalSession {
        try #require(state.terminalSessions[state.sessions[index].id])
    }

    /// `/clear` reports no status at all, so waiting for a turn to end would
    /// leave the tab on the conversation the user just threw away.
    @Test func settledOutputRefreshesIdentityWithoutATurn() async throws {
        let state = makeState()
        let registry = Registry()
        state.fetchClaudeAgents = registry.fetch
        addSession(to: state, dir: "/tmp/wt-settle")
        let startedAt = Date().addingTimeInterval(60)
        state.adoptClaudeIdentities([agent(cwd: "/tmp/wt-settle", sessionId: "A", startedAt: startedAt, pid: 7)])
        registry.agents = [agent(cwd: "/tmp/wt-settle", sessionId: "B", startedAt: startedAt, pid: 7)]

        try terminal(state).settleDelay = .milliseconds(50)
        try terminal(state).noteReturnPressed()
        try terminal(state).handleOutputData(Data("cleared".utf8))

        #expect(try await wait { state.sessions[0].agentSessionId == "B" })
    }

    /// The point of the whole change: an app nobody is using runs nothing.
    @Test func quietSessionsFetchNothing() async throws {
        let state = makeState()
        let registry = Registry()
        state.fetchClaudeAgents = registry.fetch
        for i in 0..<3 {
            addSession(to: state, dir: "/tmp/wt-quiet\(i)")
            try terminal(state, i).settleDelay = .milliseconds(50)
        }

        try await Task.sleep(for: .milliseconds(300))

        #expect(registry.fetches == 0)
    }

    /// Eight agents finishing together must not start eight processes. One
    /// more is needed after the first, because it may have looked too early.
    @Test func overlappingRequestsCoalesce() async throws {
        let state = makeState()
        let registry = Registry()
        registry.delay = .milliseconds(100)
        state.fetchClaudeAgents = registry.fetch
        addSession(to: state, dir: "/tmp/wt-many")

        for _ in 0..<5 { state.refreshClaudeIdentities(for: state.sessions[0].id) }

        #expect(try await wait { registry.fetches == 2 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(registry.fetches == 2)
    }

    @Test(arguments: [(SandboxBackend.dockerSbx, 0), (.appleContainer, 1), (.claudeNative, 1)])
    func sessionsThatShareNothingAreSkipped(_ backend: SandboxBackend, _ expected: Int) async throws {
        let state = makeState()
        let registry = Registry()
        state.fetchClaudeAgents = registry.fetch
        addSession(to: state, dir: "/tmp/wt-gate", backend: backend)

        state.refreshClaudeIdentities(for: state.sessions[0].id)

        try await Task.sleep(for: .milliseconds(200))
        #expect(registry.fetches == expected)
    }

    /// Three slow answers on a busy afternoon must not end `/clear` following
    /// for an app that stays open for weeks.
    @Test func asksAgainAfterAWhile() async throws {
        let state = makeState()
        let registry = Registry()
        registry.agents = nil
        state.fetchClaudeAgents = registry.fetch
        state.identityPause = 0.3
        addSession(to: state, dir: "/tmp/wt-later")

        for i in 1...3 {
            state.refreshClaudeIdentities(for: state.sessions[0].id)
            #expect(try await wait { registry.fetches == i })
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(400))
        state.refreshClaudeIdentities(for: state.sessions[0].id)

        #expect(try await wait { registry.fetches == 4 })
    }

    /// No claude, or one too old to answer. Asking again after every pause
    /// would start a process each time to learn the same thing.
    @Test func stopsAfterThreeFailures() async throws {
        let state = makeState()
        let registry = Registry()
        registry.agents = nil
        state.fetchClaudeAgents = registry.fetch
        addSession(to: state, dir: "/tmp/wt-old")

        for i in 1...5 {
            state.refreshClaudeIdentities(for: state.sessions[0].id)
            _ = try await wait { registry.fetches == min(i, 3) }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(registry.fetches == 3)
    }

    /// A claude that is being updated fails once and comes back.
    @Test func anAnswerResetsTheFailureCount() async throws {
        let state = makeState()
        let registry = Registry()
        state.fetchClaudeAgents = registry.fetch
        addSession(to: state, dir: "/tmp/wt-flaky")

        for (i, works) in [false, false, true, false, false, true].enumerated() {
            registry.agents = works ? [] : nil
            state.refreshClaudeIdentities(for: state.sessions[0].id)
            #expect(try await wait { registry.fetches == i + 1 })
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
