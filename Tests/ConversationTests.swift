import Testing
import Foundation
@testable import Canopy

/// `/new` and `/clear` start another conversation in the same tab. The tab has
/// to follow, or its transcript, its token count and its next launch are those
/// of the conversation that was thrown away. It must never follow somebody
/// else's.
@Suite("Conversations")
@MainActor
struct ConversationTests {
    private let fm = FileManager.default
    private let a = "01a2d11d-acdf-7b63-8f69-bb24d54bff62"
    private let b = "01a2d11e-d08e-7da1-95ef-03197583624b"

    private func withState(_ body: (AppState, String) async throws -> Void) async throws {
        let dir = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-conv-\(UUID().uuidString)"
        try fm.createDirectory(atPath: dir + "/work", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let state = AppState(configDir: dir + "/config")
        state.agentEnvironment = AgentEnvironment(home: dir)
        state.openFiles = { _, _ in [] }
        state.fetchClaudeAgents = { nil }
        // A finished turn raises one, and macOS has no notifications in a test.
        state.postSessionNotification = { _, _, _, _ in }
        defer { state.stopAllSessions() }
        try await body(state, dir)
    }

    /// A tab whose agent is in front and has said who it is.
    @discardableResult
    private func tab(
        _ state: AppState, _ agent: AgentKind, _ id: String?, _ dir: String, says app: String? = nil
    ) throws -> (UUID, TerminalSession) {
        let session = SessionInfo(name: "s", workingDirectory: dir + "/work", agent: agent, agentSessionId: id)
        state.sessions.append(session)
        let terminal = state.terminalSession(for: session)
        terminal.foreground = { .program(77) }
        let name = try app ?? #require(Agents.adapter(for: agent)).reportedName
        report(terminal, "state=idle:app=\(name)")
        return (session.id, terminal)
    }

    private func report(_ terminal: TerminalSession, _ text: String) {
        _ = terminal.handleStatusPayload(ArraySlice(text.utf8))
    }

    private func id(_ state: AppState, _ tab: UUID) -> String? {
        state.sessions.first { $0.id == tab }?.agentSessionId
    }

    private func wait(_ seconds: TimeInterval = 15, until condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func rollout(_ time: String, _ id: String) -> String {
        "/h/.codex/sessions/2027/01/01/rollout-2027-01-01T\(time)-\(id).jsonl"
    }

    // MARK: - Finding the id

    @Test func listsFilesHeldByAnotherProcess() async throws {
        let file = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-held-\(UUID().uuidString)"
        fm.createFile(atPath: file, contents: nil)
        defer { try? fm.removeItem(atPath: file) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        let words = ["sh", "-c", "exec 3<'\(file)'; sleep 20; :"]
        var arguments: [UnsafeMutablePointer<CChar>?] = words.map { word in strdup(word) }
        arguments.append(nil)
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        #expect(posix_spawn(&pid, "/bin/sh", nil, &attributes, &arguments, nil) == 0)
        defer { kill(-pid, SIGKILL); waitpid(pid, nil, 0) }

        #expect(try await wait { OpenFiles.paths(inGroup: pid).contains(file) })
        #expect(!OpenFiles.paths(inGroup: getpgrp()).contains(file))
        #expect(OpenFiles.paths(inGroup: 0).isEmpty)
    }

    /// Vibe's server holds the lock. It is started by Vibe, in a group of its
    /// own. What the server starts in turn is the work, which can be anything.
    @Test func listsFilesHeldByAChildButNotByItsChildren() async throws {
        let base = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-held-\(UUID().uuidString)"
        let (child, grandchild) = (base + "-child", base + "-grandchild")
        for file in [child, grandchild] { fm.createFile(atPath: file, contents: nil) }
        defer { for file in [child, grandchild] { try? fm.removeItem(atPath: file) } }

        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `set -m` gives what runs in the background a group of its own.
        parent.arguments = ["-c", "set -m; (exec 3<'\(child)'; (exec 4<'\(grandchild)'; sleep 20; :) & wait) & echo $!; wait"]
        let output = Pipe()
        parent.standardOutput = output
        try parent.run()
        var line = Data()
        while !line.contains(0x0A) { line.append(output.fileHandleForReading.availableData) }
        let server = try #require(pid_t(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .newlines)))
        defer { kill(-server, SIGKILL); parent.terminate() }
        #expect(getpgid(server) == server)

        // The test's own group is the parent's.
        #expect(try await wait { OpenFiles.paths(inGroup: server).contains(grandchild) })
        let group = getpgid(parent.processIdentifier)
        #expect(!OpenFiles.paths(inGroup: group).contains(child))
        let found = OpenFiles.paths(inGroup: group, andChildren: true)
        #expect(found.contains(child))
        #expect(!found.contains(grandchild))
    }

    /// Codex runs commands itself, and one of them can be another Codex.
    @Test func onlyVibeIsLookedForInItsChildren() async throws {
        try await withState { state, dir in
            state.openFiles = { _, andChildren in
                andChildren ? [self.rollout("12-00-00", self.b), "/h/active/\(self.b).lock"] : []
            }
            let (vibe, _) = try self.tab(state, .vibe, self.a, dir)
            state.refreshConversation(for: vibe)
            #expect(self.id(state, vibe) == self.b)
            state.sessions.removeAll()
            let (codex, _) = try self.tab(state, .codex, self.a, dir)
            state.refreshConversation(for: codex)
            #expect(self.id(state, codex) == self.a)
        }
    }

    /// OpenCode never says that it is done: its work just stops.
    @Test func openCodeIsDoneWhenItsWorkStops() async throws {
        try await withState { state, dir in
            let (_, terminal) = try self.tab(state, .opencode, nil, dir)
            let id = "ses_BBBBBBBBBBBBBBBBBBBBBBBBBB"
            self.report(terminal, "state=working:app=opencode")
            self.report(terminal, "state=working:id=\(id):app=opencode")
            self.report(terminal, "state=clear:id=\(id)")
            #expect(terminal.activity == .working)
            self.report(terminal, "state=idle:app=opencode")
            #expect(terminal.activity == .justFinished)
            self.report(terminal, "state=idle:app=opencode")
            #expect(terminal.activity == .justFinished, "said twice, and still news")

            // A refused permission ends the turn too, and you were there.
            self.report(terminal, "state=working:app=opencode")
            self.report(terminal, "state=blocked:kind=permission:app=opencode")
            self.report(terminal, "state=idle:app=opencode")
            #expect(terminal.activity == .idle)
        }
    }

    /// Claude does say so. Going quiet means that it was interrupted.
    @Test func othersAreNotDoneWhenTheirWorkStops() async throws {
        try await withState { state, dir in
            for kind in AgentKind.all where kind != .opencode {
                let (_, terminal) = try self.tab(state, kind, nil, dir)
                let app = try #require(Agents.adapter(for: kind)).reportedName
                self.report(terminal, "state=working:app=\(app)")
                self.report(terminal, "state=idle:app=\(app)")
                #expect(terminal.activity == .idle)
            }
        }
    }

    @Test func codexTakesTheNewestOpenFile() {
        let codex = CodexAdapter()
        #expect(codex.conversationId(openFiles: [
            rollout("12-59-47", b), "/h/.codex/thread_history_1.sqlite", rollout("12-58-32", a),
        ]) == b)
        #expect(codex.conversationId(openFiles: ["/h/.codex/thread_history_1.sqlite"]) == nil)
        #expect(codex.conversationId(openFiles: ["/h/.codex/sessions/rollout-x-reboot.jsonl"]) == nil)
    }

    /// `/review` and helpers write files of their own, newer than the tab's.
    @Test func codexHelpersAreNotTheConversation() async throws {
        try await withState { _, dir in
            let files = [
                (self.a, #"{"type":"session_meta","payload":{"source":"cli","thread_source":"user"}}"#),
                (self.b, #"{"type":"session_meta","payload":{"source":{"subagent":"review"},"thread_source":"subagent"}}"#),
            ].enumerated().map { n, file in
                (path: dir + "/rollout-2027-01-01T12-00-0\(n)-\(file.0).jsonl", text: file.1)
            }
            for file in files { try (file.text + "\n{}\n").write(toFile: file.path, atomically: true, encoding: .utf8) }
            #expect(CodexAdapter().conversationId(openFiles: files.map(\.path)) == self.a)
        }
    }

    @Test func vibeTakesTheLockName() {
        let vibe = VibeAdapter()
        func lock(_ id: String) -> String { "/h/.vibe/logs/session/active/\(id).lock" }
        #expect(vibe.conversationId(openFiles: ["/h/.vibe/vibe.log", lock(a)]) == a)
        #expect(vibe.conversationId(openFiles: [lock(a), lock(b)]) == nil, "which one is the tab's?")
        #expect(vibe.conversationId(openFiles: [lock("last-cleanup")]) == nil)
    }

    /// OpenCode's database with a conversation in it, in the tab's folder.
    private func openCodeConversation(_ id: String, _ dir: String, folder: String? = nil) throws {
        let database = dir + "/.local/share/opencode/opencode.db"
        if !fm.fileExists(atPath: database) { _ = try AgentSample(.opencode, in: dir) }
        try AgentSample.run("""
            INSERT INTO session_v2 (id,project_id,slug,directory,title,version,time_created,time_updated)
            SELECT '\(id)', project_id, 's', '\(folder ?? dir + "/work")', 't', '1', 0, 0 FROM session_v2 LIMIT 1
            """, in: database)
    }

    @Test func openCodeIdComesFromItsReports() async throws {
        try await withState { state, dir in
            try self.openCodeConversation("ses_BBBBBBBBBBBBBBBBBBBBBBBBBB", dir)
            let (tab, terminal) = try self.tab(state, .opencode, "ses_AAAAAAAAAAAAAAAAAAAAAAAAAA", dir)
            self.report(terminal, "state=working:id=ses_BBBBBBBBBBBBBBBBBBBBBBBBBB:app=opencode")
            self.report(terminal, "state=idle:app=opencode")
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == "ses_BBBBBBBBBBBBBBBBBBBBBBBBBB")
        }
    }

    /// Any program in a tab can write such a report, also one the agent only
    /// displays. It must not bring another folder's conversation in here.
    @Test func openCodeFollowsOnlyItsFolder() async throws {
        try await withState { state, dir in
            let other = "ses_BBBBBBBBBBBBBBBBBBBBBBBBBB", unknown = "ses_CCCCCCCCCCCCCCCCCCCCCCCCCC", own = "ses_AAAAAAAAAAAAAAAAAAAAAAAAAA"
            try self.openCodeConversation(other, dir, folder: dir + "/elsewhere")
            let (tab, terminal) = try self.tab(state, .opencode, own, dir)
            for id in [other, unknown] {
                self.report(terminal, "state=working:id=\(id):app=opencode")
                self.report(terminal, "state=idle:app=opencode")
                state.refreshConversation(for: tab)
                #expect(self.id(state, tab) == own)
            }
        }
    }

    @Test func codexTrustPromptIsNotAConversation() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .codex, nil, dir)
            self.report(terminal, "state=blocked:kind=permission:id=startup/trust:app=codex")
            state.refreshConversation(for: tab)
            #expect(terminal.reportedConversationId == nil)
            #expect(self.id(state, tab) == nil)
        }
    }

    // MARK: - Pi, which gives no sign

    private func piFile(_ dir: String, _ id: String, cwd: String? = nil, folder: String? = nil, written: Date? = nil) throws {
        let name = "--" + (dir + "/work").dropFirst().replacing("/", with: "-") + "--"
        let folder = dir + "/.pi/agent/sessions/" + (folder ?? name)
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try (#"{"type":"session","version":3,"id":"\#(id)","cwd":"\#(cwd ?? dir + "/work")"}"# + "\n")
            .write(toFile: folder + "/2027-01-01T12-00-00-000Z_\(id).jsonl", atomically: true, encoding: .utf8)
        if let written {
            try fm.setAttributes([.modificationDate: written], ofItemAtPath: folder + "/2027-01-01T12-00-00-000Z_\(id).jsonl")
        }
    }

    /// Nobody leaves a conversation and asks something else within a second.
    private func wasLeft(_ id: String, _ dir: String) throws {
        try piFile(dir, id, written: Date().addingTimeInterval(-5))
    }

    /// What a tab's Pi does between "working" and "idle".
    private func turn(_ terminal: TerminalSession, _ body: () throws -> Void) async throws {
        try await Task.sleep(for: .milliseconds(30))
        report(terminal, "state=working:app=pi")
        try body()
        report(terminal, "state=idle:app=pi")
    }

    @Test func piFollowsTheFileItsTurnWrote() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try self.piFile(dir, UUID().uuidString.lowercased())
            try await self.turn(terminal) { try self.piFile(dir, UUID().uuidString.lowercased(), cwd: "/elsewhere") }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a, "another turn's, and another folder's")

            try await self.turn(terminal) { try self.piFile(dir, self.b) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.b)
            // `/resume`, back to one that is older.
            try self.wasLeft(self.b, dir)
            try await self.turn(terminal) { try self.piFile(dir, self.a) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a)
        }
    }

    /// The next turn tells.
    @Test func piDoesNotGuessBetweenTwo() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try await self.turn(terminal) {
                try self.piFile(dir, self.b)
                try self.piFile(dir, UUID().uuidString.lowercased())
            }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a)
            try await self.turn(terminal) { try self.piFile(dir, self.b) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.b)
        }
    }

    /// Someone else's Pi in the same folder, while this tab's goes on.
    @Test func piStaysWithAConversationThatGrows() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try await self.turn(terminal) {
                try self.piFile(dir, self.a)
                try self.piFile(dir, self.b)
            }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a)
        }
    }

    /// Pi writes the question at once. A busy Canopy reads "working" later.
    @Test func piStaysWhenItsTurnIsNoticedLate() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try await self.turn(terminal) {
                try self.piFile(dir, self.a, written: Date().addingTimeInterval(-0.6))
                try self.piFile(dir, self.b)
            }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a)
        }
    }

    /// Return on `/help` in one tab, while another tab's first turn after
    /// `/new` is still running. They would end up with each other's.
    @Test func idlePiDoesNotTakeWhatAnotherTabStarted() async throws {
        try await withState { state, dir in
            let c = UUID().uuidString.lowercased()
            let (first, working) = try self.tab(state, .pi, self.a, dir)
            let (second, idle) = try self.tab(state, .pi, self.b, dir)
            state.refreshConversation(for: second)
            try await self.turn(working) { try self.piFile(dir, self.a) }
            try await self.turn(idle) { try self.piFile(dir, self.b) }
            try self.wasLeft(self.a, dir)
            try await self.turn(working) {
                try self.piFile(dir, c)
                state.refreshConversation(for: second)
                #expect(self.id(state, second) == self.b)
            }
            state.refreshConversation(for: second)
            #expect(self.id(state, second) == self.b)
            state.refreshConversation(for: first)
            #expect(self.id(state, first) == c)
        }
    }

    /// Nothing was saved in this tab's turn, and then someone else's Pi went on.
    @Test func whatIsWrittenAfterATurnIsNotFromIt() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try await self.turn(terminal) { try self.piFile(dir, self.b, written: Date().addingTimeInterval(5)) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a)
        }
    }

    /// A question in the middle does not end a turn.
    @Test func aTurnGoesOnWhileItIsBlocked() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .pi, self.a, dir)
            try await self.turn(terminal) {
                try self.piFile(dir, self.b)
                self.report(terminal, "state=blocked:kind=permission:app=pi")
                Thread.sleep(forTimeInterval: 1.2)
                self.report(terminal, "state=working:app=pi")
            }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.b)
        }
    }

    // MARK: - Whose conversation

    /// The user left Codex and started Vibe, or `codex`, in a tab for another.
    @Test func anotherAgentsConversationIsNotAdopted() async throws {
        try await withState { state, dir in
            state.openFiles = { _, _ in [self.rollout("12-00-00", self.b), "/h/active/\(self.b).lock"] }
            for (agent, app) in [(AgentKind.codex, "vibe"), (.vibe, "codex")] {
                let (tab, _) = try self.tab(state, agent, self.a, dir, says: app)
                state.refreshConversation(for: tab)
                #expect(self.id(state, tab) == self.a)
            }

            var asked = false
            state.fetchClaudeAgents = { asked = true; return [] }
            let (claude, _) = try self.tab(state, .claude, self.a, dir, says: "codex")
            state.refreshConversation(for: claude)
            try await Task.sleep(for: .milliseconds(100))
            #expect(!asked)
        }
    }

    /// Nobody has said who they are, or they have left.
    @Test func onlyAnAgentInFrontIsFollowed() async throws {
        try await withState { state, dir in
            state.openFiles = { _, _ in [self.rollout("12-00-00", self.b)] }
            let (tab, terminal) = try self.tab(state, .codex, self.a, dir)
            terminal.foreground = { .program(78) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a, "another program")
            terminal.foreground = { .shell }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.a, "the shell")
            terminal.foreground = { .program(77) }
            state.refreshConversation(for: tab)
            #expect(self.id(state, tab) == self.b)
        }
    }

    @Test func neverTakesAnIdAnotherTabHolds() async throws {
        try await withState { state, dir in
            let open = "ses_BBBBBBBBBBBBBBBBBBBBBBBBBB"
            state.openFiles = { _, _ in [self.rollout("12-00-00", self.b), "/h/active/\(self.b).lock"] }
            // However the other tab spells it.
            state.sessions = [
                SessionInfo(name: "x", workingDirectory: "/", agentSessionId: self.b.uppercased()),
                SessionInfo(name: "y", workingDirectory: "/", agentSessionId: open),
            ]
            var tabs: [UUID] = []
            for agent in AgentKind.all {
                let (tab, terminal) = try self.tab(state, agent, nil, dir)
                if agent == .opencode {
                    try self.openCodeConversation(open, dir)
                    self.report(terminal, "state=idle:id=\(open):app=opencode")
                }
                if agent == .pi { try await self.turn(terminal) { try self.piFile(dir, self.b) } }
                tabs.append(tab)
            }
            state.adoptClaudeIdentities([ClaudeAgent(
                cwd: dir + "/work", sessionId: self.b, startedAt: Date().addingTimeInterval(60).timeIntervalSince1970 * 1000, pid: 7)])
            for tab in tabs {
                state.refreshConversation(for: tab)
                #expect(self.id(state, tab) == nil)
            }
            // The same four, once nobody holds them.
            state.sessions.removeFirst(2)
            for (agent, tab) in zip(AgentKind.all, tabs) where agent != .claude {
                state.refreshConversation(for: tab)
                #expect(self.id(state, tab) != nil)
                if agent != .opencode { state.sessions.removeAll { $0.id == tab } }
            }
        }
    }

    private func claudeTranscript(_ dir: String, _ id: String) throws {
        let folder = ClaudeSessionFinder.projectDirectory(for: dir + "/work", claudeFolder: dir + "/.claude")
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "{}\n".write(toFile: folder + "/\(id).jsonl", atomically: true, encoding: .utf8)
    }

    /// Two tabs resuming one conversation write over each other.
    @Test func openingAWorktreeTwiceDoesNotShareItsConversation() async throws {
        try await withState { state, dir in
            try self.claudeTranscript(dir, self.a)
            let project = Project(name: "p", repositoryPath: dir)
            state.addProject(project)
            let first = state.openWorktreeSession(project: project, worktreePath: dir + "/work", branch: "b")
            let second = state.openWorktreeSession(project: project, worktreePath: dir + "/work", branch: "b")
            #expect(self.id(state, first) == self.a)
            #expect(self.id(state, second) == nil)
        }
    }

    /// Two old tabs without an id, in one folder.
    @Test func missingIdsAreFilledOnce() async throws {
        try await withState { state, dir in
            try self.claudeTranscript(dir, self.a)
            for name in ["x", "y"] { state.createSession(name: name, directory: dir + "/work") }
            state.sessions = []
            state.loadSessions()
            #expect(state.sessions.map(\.agentSessionId) == [self.a, nil])
        }
    }

    // MARK: - Claude

    @Test func twoClaudesInOneFolderKeepTheirOwn() async throws {
        try await withState { state, dir in
            let (first, _) = try self.tab(state, .claude, "one", dir)
            let (second, _) = try self.tab(state, .claude, "two", dir)
            let later = Date().addingTimeInterval(60).timeIntervalSince1970 * 1000
            func running(_ one: String, _ two: String) -> [ClaudeAgent] {
                [ClaudeAgent(cwd: dir + "/work", sessionId: one, startedAt: later, pid: 1),
                 ClaudeAgent(cwd: dir + "/work", sessionId: two, startedAt: later + 1, pid: 2)]
            }
            state.adoptClaudeIdentities(running("one", "two"))
            #expect([self.id(state, first), self.id(state, second)] == ["one", "two"])
            state.adoptClaudeIdentities(running("one", "cleared"))
            #expect([self.id(state, first), self.id(state, second)] == ["one", "cleared"])
        }
    }

    @Test func theFolderItselfComesBeforeTheOnesBelow() {
        let agents = [
            ClaudeAgent(cwd: "/tmp/wt/sub", sessionId: "below", startedAt: 1, pid: 1),
            ClaudeAgent(cwd: "/tmp/wt", sessionId: "here", startedAt: 2, pid: 2),
        ]
        guard case .one(let found) = ClaudeAgentsService.agent(forWorktree: "/tmp/wt", in: agents) else {
            Issue.record("ambiguous"); return
        }
        #expect(found.sessionId == "here")
        guard case .one(let held) = ClaudeAgentsService.agent(forWorktree: "/tmp/wt", in: agents, holding: "below") else {
            Issue.record("ambiguous"); return
        }
        #expect(held.sessionId == "below")
    }

    // MARK: - When to look

    /// Codex and Pi create their file during the first turn, which can be long
    /// after Return.
    @Test func aFinishedTurnIsWorthALook() async throws {
        try await withState { state, dir in
            let (tab, terminal) = try self.tab(state, .codex, nil, dir)
            terminal.settleDelay = .milliseconds(50)
            terminal.noteReturnPressed()
            self.report(terminal, "state=idle:app=codex")
            try await Task.sleep(for: .milliseconds(200))
            self.report(terminal, "state=working:app=codex")
            state.openFiles = { _, _ in [self.rollout("12-00-00", self.a)] }
            self.report(terminal, "state=done:app=codex")
            #expect(try await self.wait { self.id(state, tab) == self.a })
        }
    }

    /// OpenCode can change conversation with a key that is not Return.
    @Test func aNewReportedIdIsWorthALook() async throws {
        try await withState { state, dir in
            try self.openCodeConversation("ses_CCCCCCCCCCCCCCCCCCCCCCCCCC", dir)
            let (tab, terminal) = try self.tab(state, .opencode, nil, dir)
            terminal.settleDelay = .milliseconds(50)
            try await Task.sleep(for: .milliseconds(200))
            self.report(terminal, "state=idle:id=ses_CCCCCCCCCCCCCCCCCCCCCCCCCC:app=opencode")
            #expect(try await self.wait { self.id(state, tab) == "ses_CCCCCCCCCCCCCCCCCCCCCCCCCC" })
        }
    }
}
