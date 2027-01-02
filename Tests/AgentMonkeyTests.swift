import Testing
import AppKit
import Combine
import SwiftUI
@testable import Canopy

/// Does things at random to tabs with all five agents in them, and checks after
/// each that nothing was lost or mixed up. The agents are one script
/// (`Fixtures/monkey/agent`), which also writes down what it is really on.
///
///     CANOPY_MONKEY=40 CANOPY_SEED=11 swift test --filter AgentMonkeyTests
///
/// With `CANOPY_MONKEY_WINDOW=1` it also clicks and types in the real main
/// window, off screen. Nothing it clicks can reach the clipboard, another app
/// or a file panel.
@Suite("Agent monkey", .enabled(if: ProcessInfo.processInfo.environment["CANOPY_MONKEY"] != nil))
@MainActor
struct AgentMonkeyTests {
    @Test func doesThingsAtRandom() async throws {
        let environment = ProcessInfo.processInfo.environment
        let monkey = try Monkey(
            seed: environment["CANOPY_SEED"].flatMap(UInt64.init) ?? .random(in: 1...999_999),
            hasWindow: environment["CANOPY_MONKEY_WINDOW"] != nil)
        try await monkey.run(seconds: environment["CANOPY_MONKEY"].flatMap(Double.init) ?? 40)
        #expect(monkey.problems.isEmpty)
    }
}

/// The same numbers for the same seed.
private struct SeededNumbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor
private final class Monkey {
    private let seed: UInt64
    private var numbers: SeededNumbers
    private let root: String
    private let folders: [String]
    private let everything: AgentEnvironment
    private var state: AppState
    private var window: NSWindow?
    private var sheet: NSWindow?
    private var watches: [AnyCancellable] = []

    private(set) var problems: [String: Int] = [:]
    private var notes: [String: Int] = [:]
    private var action = "start"
    private var steps = 0
    private var quits = 0
    private var branches = 0
    private var working = 0
    private var isFileDamaged = false

    /// Every tab there ever was: its agent and folder, which never change.
    private var born: [UUID: (agent: AgentKind, folder: String)] = [:]
    private var open: Set<UUID> = []
    private var closed: Set<UUID> = []
    /// Tabs whose shell ended close by themselves. Kept to tell them apart.
    private var terminals: [UUID: [TerminalSession]] = [:]
    private var splits: [TerminalSession] = []
    /// Conversations a tab went to after the one it had.
    private var moves: [(tab: UUID, agent: AgentKind, id: String, how: String)] = []
    /// Tabs where an agent's name was typed. That one is in no sandbox.
    private var typed: Set<UUID> = []

    private static let unknownAgent = AgentKind(rawValue: "agent-from-the-future")
    private static let names = [
        "ok", "", "  ", "a/b", String(repeating: "x", count: 400), "'; touch PWNED; '", "$(touch PWNED)",
        "é🙂\u{202E}", "--flag", "new\nline",
    ]

    init(seed: UInt64, hasWindow: Bool) throws {
        self.seed = seed
        numbers = SeededNumbers(state: seed)
        let root = SandboxBackend.realResolvedPath(NSTemporaryDirectory()) + "/canopy-monkey-\(seed)-\(UUID().uuidString.prefix(6))"
        let folders = ["a", "b ü", "repo", "-dash"].map { root + "/work/" + $0 }
        self.root = root
        self.folders = folders
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        for folder in ["bin", "registry", "live", "home", "config", "added"].map({ root + "/" + $0 }) + folders {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        var environment = AgentEnvironment(home: root + "/home")
        for kind in AgentKind.all {
            let path = root + "/bin/" + kind.rawValue
            try FileManager.default.createSymbolicLink(
                at: URL(fileURLWithPath: path), withDestinationURL: fixtures.appendingPathComponent("monkey/agent"))
            environment.executables[kind] = path
        }
        environment.variables = ["MONKEY_ROOT": root, "MONKEY_FIXTURES": fixtures.appendingPathComponent("agents").path]
        everything = environment
        // `/etc/zprofile` puts the user's own programs first.
        try "export PATH='\(root)/bin:/usr/bin:/bin' SSH_AUTH_SOCK=\n".write(toFile: root + "/home/.zprofile", atomically: true, encoding: .utf8)
        try "x".write(toFile: root + "/config/marker", atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho made-up\n".write(toFile: root + "/bin/gh", atomically: true, encoding: .utf8)
        chmod(root + "/bin/gh", 0o755)
        _ = try AgentSample(.opencode, in: root + "/home")
        for folder in folders.suffix(2) {
            Self.shell("cd \"$1\" && git init -q -b main && git config user.email a@b && git config user.name t && echo hi > f && git add f && git commit -qm init && git branch dev", folder)
        }
        state = AppState(configDir: root + "/config")
        if hasWindow { openWindow() }
        prepare()
        for (folder, name) in zip(folders.suffix(2), ["Normal", ""]) { state.addProject(Project(name: name, repositoryPath: folder)) }
    }

    private static func shell(_ command: String, _ argument: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command, "sh", argument]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    private func pick<C: Collection>(_ from: C) -> C.Element { from.randomElement(using: &numbers)! }
    private func chance(_ one: Int) -> Bool { Int.random(in: 0..<one, using: &numbers) == 0 }
    private func broken(_ what: String) { problems["\(what), after \(action)", default: 0] += 1 }

    // MARK: - Canopy, started

    private func prepare() {
        state.askLoginShell = { [everything] in everything }
        state.agentEnvironment = everything
        state.claudeToken = MemoryStore("made-up-token")
        state.settings.checkForUpdatesOnLaunch = false
        state.postSessionNotification = { [weak self] _, _, _, _ in self?.notes["notifications", default: 0] += 1 }
        // Before anything is drawn, so that no shell starts with the user's own
        // environment, history and programs.
        watches = [
            state.$sessions.sink { [weak self] in self?.sessionsWillBe($0) },
            state.$splitSessionIds.sink { [weak self] ids in
                guard let self else { return }
                for id in ids {
                    guard let split = state.splitTerminalSessions[id], !splits.contains(where: { $0 === split }) else { continue }
                    isolate(split, tab: "split-\(id)")
                    splits.append(split)
                }
            },
        ]
        window?.contentView = NSHostingView(rootView: MainWindow().environmentObject(state))
    }

    private func isolate(_ terminal: TerminalSession, tab: String) {
        let variables = everything.variables.merging([
            "HOME": root + "/home", "SHELL": "/bin/zsh", "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
            "TMPDIR": NSTemporaryDirectory(), "PATH": root + "/bin:/usr/bin:/bin", "TAB": tab,
        ]) { $1 }
        terminal.environment = { variables.map { "\($0)=\($1)" } }
        terminal.settleDelay = .milliseconds(250)
    }

    private func sessionsWillBe(_ sessions: [SessionInfo]) {
        let before = Dictionary(state.sessions.map { ($0.id, $0) }) { $1 }
        for session in sessions {
            if born[session.id] == nil { born[session.id] = (session.agent, session.workingDirectory) }
            open.insert(session.id)
            if let old = before[session.id]?.agentSessionId, let new = session.agentSessionId, old != new {
                let terminal = state.terminalSessions[session.id]
                moves.append((session.id, session.agent, new, "from \(old) after \(action), step \(steps), in front \(terminal.map { "\($0.foreground())" } ?? "-"), process \(terminal?.adoptedClaudeProcess.map { "\($0.pid)" } ?? "-")"))
            }
            let terminal = state.terminalSession(for: session)
            guard terminals[session.id]?.contains(where: { $0 === terminal }) != true else { continue }
            isolate(terminal, tab: session.id.uuidString)
            terminals[session.id, default: []].append(terminal)
        }
    }

    /// As when the app quits and is opened again, here with something in the
    /// saved file that this version does not understand.
    private func quitAndOpen() async throws {
        action = "quit"
        quits += 1
        closeSheet()
        state.saveSessionsBeforeTermination()
        // A guess is not saved. The next start looks for the newest again, and
        // that can be another by then.
        let before = state.sessions.map { session in
            var session = session
            if state.guessedConversations.contains(session.id) { session.agentSessionId = nil }
            return session
        }
        window?.contentView = nil
        watches = []
        state.stopAllSessions()
        let file = root + "/config/v2/sessions.json"
        isFileDamaged = false
        if chance(2), let data = FileManager.default.contents(atPath: file),
           var saved = try JSONSerialization.jsonObject(with: data) as? [Any] {
            isFileDamaged = chance(2)
            let entry: [String: Any] = isFileDamaged ? ["id": 7] : [
                "id": UUID().uuidString, "name": "later", "workingDirectory": folders[0], "createdAt": 0,
                "agent": Self.unknownAgent.rawValue, "sandboxBackend": "firecracker", "fromTheFuture": [1, 2],
            ]
            saved.insert(entry as Any, at: Int.random(in: 0...saved.count, using: &numbers))
            try JSONSerialization.data(withJSONObject: saved).write(to: URL(fileURLWithPath: file))
        }
        state = AppState(configDir: root + "/config")
        prepare()
        state.loadProjects()
        state.loadSessions()
        action = isFileDamaged ? "opening a damaged file" : "opening"
        let after = state.sessions.filter { session in before.contains { $0.id == session.id } }
        if after.map(\.id) != before.map(\.id) { broken("the tabs or their order changed") }
        for (old, new) in zip(before, after) where !isSame(old, new) {
            broken("a tab came back different")
            for session in [old, new] { print("MONKEY DETAIL \(String(decoding: (try? JSONEncoder().encode(session)) ?? Data(), as: UTF8.self))") }
        }
        if isFileDamaged, state.stateProblem == nil { broken("damage was not mentioned") }
    }

    // MARK: - What it does

    private func act() async throws {
        let session = state.sessions.randomElement(using: &numbers)
        let project = state.projects.randomElement(using: &numbers)
        // What is typed is mostly meant for an agent that is there.
        let busy = state.sessions.filter { state.terminalSessions[$0.id]?.agentInFront != nil }
        let listener = chance(4) ? session : busy.randomElement(using: &numbers) ?? session
        let terminal = listener.flatMap { state.terminalSessions[$0.id] }
        let split = session.flatMap { state.splitTerminalSessions[$0.id] }
        let agents: [AgentKind?] = AgentKind.all + [nil, nil, Self.unknownAgent]
        var actions = [
            "start", "start", "start", "start", "create", "create", "open worktree", "add worktree", "close", "ask to close",
            "rename", "move", "move in project", "swap", "sort", "select", "select project", "usage", "split", "type in split",
            "prompt", "prompt", "prompt", "prompt", "prompt", "prompt", "answer", "answer", "answer", "new conversation", "new conversation", "new conversation",
            "leave agent", "other agent", "crash agent", "pause agent", "keys", "junk report", "close shell", "settings",
            "project settings", "remove project", "environment", "retry", "read conversation", "count tokens", "lose folder",
        ]
        if window != nil {
            actions += Array(repeating: "click", count: 12) + ["key", "key", "key", "sheet", "sheet", "resize", "palette", "search", "dialogs"]
        }
        action = pick(actions)
        notes[action, default: 0] += 1

        switch action {
        case "start": if let session { state.startSession(session.id) }
        case "create":
            guard state.sessions.count < 16 else { break }
            state.createSession(
                name: pick(Self.names), directory: pick(folders + [root + "/nowhere"]),
                projectId: chance(2) ? project?.id : nil, agent: pick(agents))
            // As its tab does when it is shown.
            if let new = state.sessions.last, !chance(4) { state.startSession(new.id) }
        case "open worktree":
            guard let project, state.sessions.count < 16 else { break }
            state.openWorktreeSession(
                project: project, worktreePath: pick(folders), branch: pick([nil, "dev", "$(touch PWNED)"]),
                agent: pick(agents), agentFlags: pick([nil, "", "--flag 'a b'"]),
                sandboxBackend: pick([nil, .off, .claudeNative, .canopy]))
        case "add worktree":
            guard let project, state.sessions.count < 16, working < 2 else { break }
            branches += 1
            working += 1
            let state = state, agent = pick(agents)
            let branch = pick(["feat/\(branches)", "x y", "-bad", "é\(branches)", "same"]), base = pick(["main", "dev", "nope"])
            Task {
                do { try await state.createWorktreeSession(project: project, branchName: branch, baseBranch: base, agent: agent) }
                catch { notes["worktrees refused", default: 0] += 1 }
                working -= 1
            }
        case "close":
            guard let session, state.sessions.count > 3 else { break }
            closed.insert(session.id)
            state.performCloseSession(id: session.id)
        case "ask to close": if let session, state.settings.confirmBeforeClosing { state.closeSession(id: session.id) }
        case "rename": if let session { state.renameSession(id: session.id, to: pick(Self.names)) }
        case "move":
            let count = state.sessions.count { $0.projectId == nil }
            if count > 1 { state.movePlainSessions(from: [Int.random(in: 0..<count, using: &numbers)], to: Int.random(in: 0...count, using: &numbers)) }
        case "move in project":
            guard let project else { break }
            let count = state.sessions.count { $0.projectId == project.id }
            if count > 1 { state.moveSessionsInProject(project.id, from: [Int.random(in: 0..<count, using: &numbers)], to: Int.random(in: 0...count, using: &numbers)) }
        case "swap": if let session { state.swapSessions(session.id, pick(state.sessions).id) }
        case "sort": state.tabSortMode = pick(TabSortMode.allCases)
        case "select": state.selectSession(session?.id ?? UUID())
        case "select project": if let project { state.selectProject(project.id) }
        case "usage": state.selectUsage()
        case "split":
            guard let session else { break }
            state.toggleSplitTerminal(for: session.id)
            if window == nil { _ = state.splitTerminalSessions[session.id]?.start(frame: CGRect(x: 0, y: 0, width: 600, height: 300)) }
        case "type in split": split?.sendCommand(pick(AgentKind.all.map(\.rawValue) + ["hello", "/new", "/quit"]))
        case "prompt": 
            // Without an agent the shell runs it. That has a test of its own.
            let hasAgent = terminal.map { $0.foreground() != .shell } ?? false
            if let listener { state.sendPrompt(SavedPrompt(title: "t", body: hasAgent ? "hello {{project}}" : "hello"), to: listener) }
        case "answer": terminal?.send(text: "\r"); terminal?.noteReturnPressed()
        case "new conversation": terminal?.sendCommand(pick(["/new", "/clear"]))
        case "leave agent": if chance(2) { terminal?.sendCommand("/quit") }
        case "other agent":
            if let listener { typed.insert(listener.id) }
            terminal?.sendCommand(pick(AgentKind.all).rawValue)
        case "crash agent": if chance(3) { terminal?.sendCommand("crash") }
        case "pause agent": if chance(3) { terminal?.sendCommand("pause") }
        case "keys": terminal?.send(text: pick(["\r", "\u{3}", "\u{1a}", "fg\r", "\u{1b}", "é", "\u{4}"]))
        case "junk report":
            _ = terminal?.handleStatusPayload(ArraySlice(pick([
                "?", "", "state=done", "state=clear:id=x", "state=working:app=vibe:id=ses_AAAAAAAAAAAAAAAA", "state=blocked:app=codex:id=startup/trust",
                "state=idle:app=opencode:id=$(touch PWNED)", "state=working:app=\u{1b}[31m",
            ]).utf8))
        case "close shell": if chance(3) { terminal?.sendCommand("exit") }
        case "settings":
            var new = state.settings
            new.defaultAgent = pick(AgentKind.all + [Self.unknownAgent])
            new.agentFlags[pick(AgentKind.all).rawValue] = pick([nil, "", "--model x", "--flag 'a b'", "--x", "--y", chance(4) ? "bad\nline" : "--z"])
            new.sandboxBackend = pick([.off, .off, .claudeNative, .canopy, .canopy])
            new.otherAgentsSandbox = SandboxChoice(pick([.off, .canopy, .canopy]))
            (new.sandboxWritable, new.sandboxHidden) = additions()
            new.confirmBeforeClosing.toggle()
            new.autoStartClaude = !chance(12)
            new.disableAltScreen.toggle()
            if !state.saveSettings(new) { broken("settings were not saved") }
        case "project settings":
            guard var project else { break }
            project.agent = pick(agents)
            project.agentFlags[pick(AgentKind.all).rawValue] = pick([nil, "", "--project"])
            project.sandboxBackend = pick([nil, .off, .claudeNative, .canopy])
            project.otherAgentsSandbox = pick([nil, .off, .canopy] as [SandboxBackend?]).map { SandboxChoice($0) }
            (project.sandboxWritable, project.sandboxHidden) = additions()
            project.sandboxAllowsPush = chance(3)
            state.updateProject(project)
        case "remove project":
            guard let project, chance(8) else { break }
            closed.formUnion(state.sessions.filter { $0.projectId == project.id }.map(\.id))
            state.removeProject(id: project.id)
            state.addProject(Project(name: pick(Self.names), repositoryPath: project.repositoryPath))
        case "environment":
            var new = everything
            if chance(4) { new.executables = new.executables.filter { _ in chance(2) } }
            if chance(8) { new.isComplete = false }
            state.agentEnvironment = new
        case "retry":
            guard let session else { break }
            state.retrySession(session.id)
        case "read conversation", "count tokens":
            guard let session, let id = session.agentSessionId, let agent = Agents.adapter(for: session.agent), working < 3 else { break }
            working += 1
            let environment = everything, counts = action == "count tokens", state = state
            Task {
                if counts {
                    _ = try? agent.usage(id: id, folder: session.workingDirectory, in: environment)
                    await state.refreshUsage(ifOlderThan: 0)
                } else {
                    _ = try? await agent.transcript(id: id, folder: session.workingDirectory, in: environment)
                }
                working -= 1
            }
        case "lose folder":
            if let path = session?.worktreePath, !folders.contains(path), path.hasPrefix(root), chance(4) {
                try? FileManager.default.removeItem(atPath: path)
            }
        default: actInWindow(session, project)
        }
    }

    /// Folders to add to the sandbox, a few of which Canopy has to refuse.
    private func additions() -> (writable: [String], hidden: [String]) {
        (pick([[], [], [root + "/added"], [root + "/nowhere"], chance(4) ? [root + "/home/.claude"] : []]),
         pick([[], [], [root + "/added/secret"], chance(4) ? [root + "/home/.codex"] : []]))
    }

    // MARK: - What must always be true

    private func isSame(_ a: SessionInfo, _ b: SessionInfo) -> Bool {
        func text(_ session: SessionInfo) -> Data? {
            var session = session
            // Looked up again each time it is missing, so not saved by itself.
            if session.agent == .claude, a.agentSessionId == nil || b.agentSessionId == nil { session.agentSessionId = nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(session)
        }
        return text(a) == text(b)
    }

    private func check() {
        let sessions = state.sessions, ids = Set(sessions.map(\.id))
        if ids.count != sessions.count { broken("two tabs have one id") }
        if let active = state.activeSessionId, !ids.contains(active) { broken("the tab in front does not exist") }
        // Two agents writing to one conversation damage it.
        let conversations = sessions.compactMap { session in session.agentSessionId.map { session.agent.rawValue + $0.lowercased() } }
        if Set(conversations).count != conversations.count { broken("two tabs are on one conversation") }
        for session in sessions {
            if let first = born[session.id], first.agent != session.agent || first.folder != session.workingDirectory { broken("a tab changed agent or folder") }
            if let id = session.agentSessionId, Agents.adapter(for: session.agent)?.isValidId(id) == false { broken("\(session.agent.rawValue) got an invalid id") }
        }
        for id in open.subtracting(ids) where !closed.contains(id) {
            // In the window, a click can close one too.
            if terminals[id]?.contains(where: \.processExited) == true || window != nil { closed.insert(id) } else { broken("a tab is gone (\(born[id]?.agent.rawValue ?? "?"))"); closed.insert(id) }
        }
        if !Set(state.terminalSessions.keys).isSubset(of: ids) { broken("a terminal has no tab") }
        if !Set(state.splitTerminalSessions.keys).isSubset(of: ids) || !state.splitSessionIds.isSubset(of: ids) { broken("a split has no tab") }
        for terminal in state.terminalSessions.values {
            terminal.terminalView?.bellStyle = .none
            if (terminal.activity == .needsInput) != (terminal.agentStatus?.state == .blocked) { broken("amber does not match what was reported") }
        }
        for split in splits { split.terminalView?.bellStyle = .none }

        guard !sessions.isEmpty || FileManager.default.fileExists(atPath: root + "/config/v2/sessions.json") else { return }
        let file = StateFile<LossyArray<SessionInfo>>("sessions", label: "tabs", configDir: root + "/config")
        guard let saved = try? JSONDecoder().decode(LossyArray<SessionInfo>.self, from: Data(contentsOf: URL(fileURLWithPath: file.path))) else {
            broken("the saved tabs cannot be read")
            return
        }
        // The damage stays until something changes and is saved.
        if saved.lostPieces > 0, isFileDamaged { return }
        isFileDamaged = false
        let onDisk = Dictionary(saved.elements.map { ($0.id, $0) }) { $1 }
        if Set(onDisk.keys) != ids { broken("the saved tabs are not the open ones: \(onDisk.count) of \(ids.count)") }
        for session in sessions { if let other = onDisk[session.id], !isSame(other, session) { broken("a saved tab is out of date") } }
    }

    private struct Entry { let tab: String, app: String, id: String, pid: pid_t, event: String }

    private func truth() -> [Entry] {
        ((try? String(contentsOfFile: root + "/truth.log", encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return parts.count == 5 ? Entry(tab: parts[0], app: parts[1], id: parts[2].lowercased(), pid: pid_t(parts[3]) ?? 0, event: parts[4]) : nil
        }
    }

    /// Each agent says whether it can read Canopy's folder. Canopy must show
    /// the same.
    private func compareSandboxes() {
        let found = Dictionary(truth().filter { ["free", "confined"].contains($0.event) }.map { ($0.pid, $0.event) }) { $1 }
        for session in state.sessions where !typed.contains(session.id) {
            guard case .program(let group) = state.terminalSessions[session.id]?.foreground(), let event = found[group] else { continue }
            let sandbox = state.currentSandbox(for: session)
            notes["agents \(event)", default: 0] += 1
            if (event == "confined") != (sandbox == .canopy) { broken("\(session.agent.rawValue) is \(event), and its tab says \(sandbox.rawValue)") }
        }
    }

    /// Lets everything come to rest, then compares each tab with what its agent
    /// says it is on.
    private func compareWithAgents(_ clock: Heartbeat) async throws {
        action = "a pause"
        // What happened while Claude was not found has to be caught up with.
        state.agentEnvironment = everything
        var details: [UUID: String] = [:]
        func strays() -> [String] {
            details = [:]
            // Pi shows a conversation only once something was said in it.
            let log = truth(), last = Dictionary(log.filter { $0.app != "pi" || $0.event != "on" }.map { ($0.pid, $0) }) { $1 }
            return state.sessions.compactMap { session in
                guard let agent = Agents.adapter(for: session.agent), let terminal = state.terminalSessions[session.id],
                      terminal.agentInFront == agent.reportedName, case .program(let group) = terminal.foreground(),
                      let now = last[group], now.event != "left", !now.id.isEmpty, session.agentSessionId?.lowercased() != now.id,
                      // Nothing is looked up in the middle of a turn, and a junk report can leave a tab there.
                      ![.working, .blocked].contains(terminal.agentStatus?.state),
                      !state.isHeld(now.id, besides: session.id) else { return nil }
                // These two say nothing themselves. With another in the same
                // folder nobody can tell which is this tab's.
                if agent.kind == .claude || agent.kind == .pi {
                    let others = log.contains { $0.pid != group && $0.app == now.app && kill($0.pid, 0) == 0 }
                    if others { return nil }
                }
                details[session.id] = "\(session.agent.rawValue) tab \(session.id) has \(session.agentSessionId ?? "-"), its agent (\(group), \(now.event)) is on \(now.id), reported \(terminal.reportedConversationId ?? "-"), process \(terminal.adoptedClaudeProcess.map { "\($0.pid)" } ?? "not known"), \(terminal.agentStatus.map { "\($0.state)" } ?? "no status"), folder \(session.workingDirectory.suffix(8)), sandbox \(state.currentSandbox(for: session).rawValue), tabs here \(state.sessions.count { $0.workingDirectory == session.workingDirectory }), output \(terminal.getFullText().suffix(150).debugDescription)"
                return "\(session.agent.rawValue) moved on without its tab"
            }
        }
        for _ in 0..<60 where !strays().isEmpty { try await Task.sleep(for: .milliseconds(100)); clock.beat(action) }
        // Asked within a second of leaving a conversation, Pi is followed one
        // turn later. So one more turn has to do it.
        let late = details.keys.compactMap { id in state.sessions.contains { $0.id == id && $0.agent == .pi } ? state.terminalSessions[id] : nil }
        if !late.isEmpty {
            notes["Pi tabs asked once more", default: 0] += late.count
            try await Task.sleep(for: .milliseconds(1200))
            for terminal in late { terminal.sendCommand("hello") }
            try await Task.sleep(for: .milliseconds(600))
            for _ in 0..<60 where !strays().isEmpty || late.contains(where: { [.working, .blocked].contains($0.agentStatus?.state) }) {
                for terminal in late where terminal.agentStatus?.state == .blocked { terminal.send(text: "\r"); terminal.noteReturnPressed() }
                try await Task.sleep(for: .milliseconds(100))
                clock.beat(action)
            }
        }
        for stray in strays() { broken(stray) }
        for detail in details.values { print("MONKEY DETAIL \(detail)") }
    }

    /// What can only be told from the whole log.
    private func checkLog() {
        let log = truth()
        for entry in log where entry.event.hasPrefix("shared") || ["collision", "missing", "no token", "not saved"].contains(entry.event) {
            problems["\(entry.app): \(entry.event.prefix(6)) conversation", default: 0] += 1
        }
        for move in moves {
            guard let agent = Agents.adapter(for: move.agent) else { continue }
            let users = log.filter { $0.id == move.id.lowercased() }
            if !users.isEmpty, !users.contains(where: { $0.tab == move.tab.uuidString && $0.app == agent.reportedName }) {
                problems["\(move.agent.rawValue): a tab went to somebody else's conversation", default: 0] += 1
                print("MONKEY DETAIL \(move.agent.rawValue) tab \(move.tab) went to \(move.id) \(move.how), used by \(Set(users.map { "\($0.tab) \($0.app) \($0.pid)" }))")
            }
        }
        if let found = FileManager.default.enumerator(atPath: root)?.first(where: { ($0 as? String)?.hasSuffix("PWNED") == true }) {
            problems["a name was run as a command: \(found)", default: 0] += 1
        }
    }

    // MARK: - From start to end

    func run(seconds: Double) async throws {
        let clock = Heartbeat()
        let end = Date().addingTimeInterval(seconds)
        var nextQuit = Date().addingTimeInterval(seconds / 5)
        while Date() < end {
            steps += 1
            try await act()
            clock.beat(action)
            try await Task.sleep(for: .milliseconds(Int.random(in: chance(8) ? 100...300 : 1...25, using: &numbers)))
            clock.beat("after \(action)")
            check()
            if steps.isMultiple(of: 25) { compareSandboxes() }
            if Date() > nextQuit {
                try await compareWithAgents(clock)
                try await quitAndOpen()
                check()
                nextQuit = Date().addingTimeInterval(seconds / 5)
            }
        }
        try await compareWithAgents(clock)
        clock.stop()
        action = "the end"
        try await quitAndOpen()
        state.stopAllSessions()
        window?.contentView = nil
        // A program that ignores the hangup is given five seconds.
        let shells = (terminals.values.flatMap { $0 } + splits).compactMap { $0.terminalView?.process.shellPid }
        func left() -> [pid_t] { Set(shells + truth().map(\.pid)).filter { $0 > 1 && kill($0, 0) == 0 } }
        for _ in 0..<80 where !left().isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        for pid in left() {
            let name = truth().last { $0.pid == pid }.map { "\($0.app), \($0.event)" } ?? "a shell"
            problems["still running: \(name)", default: 0] += 1
        }
        checkLog()
        let log = truth()
        print("MONKEY seed \(seed): \(steps) steps, \(quits) quits, \(born.count) tabs, \(Set(log.map(\.pid)).count) agents, \(Set(log.map(\.id)).count) conversations, \(moves.count) changes of conversation, longest wait \(String(format: "%.2f", clock.worst.time)) s \(clock.worst.during)")
        print("MONKEY did \(notes.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        for (what, count) in problems.sorted(by: { $0.value > $1.value }) { print("MONKEY PROBLEM \(count)× \(what)") }
        SandboxGround.removeTemporaryFolders(config: root + "/config")
        if problems.isEmpty { try? FileManager.default.removeItem(atPath: root) } else { print("MONKEY kept \(root)") }
    }

    /// The longest the main thread was busy.
    private final class Heartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date(), doing = "start", isDone = false
        private(set) var worst = (time: 0.0, during: "")
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ !isDone }) {
                    usleep(20_000)
                    lock.withLock {
                        let time = Date().timeIntervalSince(last)
                        if time > worst.time, !isDone { worst = (time, doing) }
                    }
                }
            }
        }
        func beat(_ next: String) { lock.withLock { last = Date(); doing = next } }
        func stop() { lock.withLock { isDone = true } }
    }

    // MARK: - The window

    private func openWindow() {
        Self.stayInside()
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        // Without its loop a click never arrives.
        RunLoop.main.perform { MainActor.assumeIsolated { NSApplication.shared.run() } }
        let window = NSWindow(
            contentRect: NSRect(x: -30000, y: -30000, width: 1200, height: 800), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        self.window = window
        // A menu would wait for a person.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            RunLoop.main.perform(inModes: [.eventTracking, .common]) { MainActor.assumeIsolated { menu?.cancelTrackingWithoutAnimation() } }
        }
    }

    /// No clipboard, no other app, no panel, no beep.
    private static func stayInside() {
        func replace(_ type: AnyClass, _ name: String, isClassMethod: Bool = false, with block: Any) {
            let selector = NSSelectorFromString(name)
            guard let method = isClassMethod ? class_getClassMethod(type, selector) : class_getInstanceMethod(type, selector) else {
                Issue.record("no \(name)")
                return
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        let board = NSPasteboard(name: NSPasteboard.Name("canopy-monkey"))
        replace(NSPasteboard.self, "generalPasteboard", isClassMethod: true, with: { _ in board } as @convention(block) (AnyObject) -> NSPasteboard)
        let beep: @convention(block) (AnyObject, Selector) -> Void = { _, _ in }
        for type in [NSResponder.self, NSWindow.self] { replace(type, "noResponderFor:", with: beep) }
        replace(NSWorkspace.self, "openURL:", with: { _, _ in true } as @convention(block) (AnyObject, NSURL) -> Bool)
        replace(NSWorkspace.self, "openURLs:withApplicationAtURL:configuration:completionHandler:",
                with: { _, _, _, _, _ in } as @convention(block) (AnyObject, NSArray, NSURL, AnyObject, AnyObject?) -> Void)
        replace(NSWorkspace.self, "selectFile:inFileViewerRootedAtPath:", with: { _, _, _ in true } as @convention(block) (AnyObject, NSString?, NSString) -> Bool)
        replace(NSWorkspace.self, "activateFileViewerSelectingURLs:", with: { _, _ in } as @convention(block) (AnyObject, NSArray) -> Void)
        for type in [NSSavePanel.self, NSOpenPanel.self] {
            replace(type, "beginWithCompletionHandler:", with: { _, _ in } as @convention(block) (AnyObject, AnyObject) -> Void)
            replace(type, "runModal", with: { _ in 0 } as @convention(block) (AnyObject) -> Int)
        }
        // Escape in a text field shows a list of words and waits for a key.
        replace(NSTextView.self, "complete:", with: { _, _ in } as @convention(block) (AnyObject, AnyObject?) -> Void)
        replace(NSAlert.self, "runModal", with: { _ in 0 } as @convention(block) (AnyObject) -> Int)
    }

    private func closeSheet() {
        sheet?.contentView = nil
        sheet?.orderOut(nil)
        sheet = nil
    }

    private func actInWindow(_ session: SessionInfo?, _ project: Project?) {
        guard let window else { return }
        let target = pick([window] + window.sheets + (sheet.map { [$0, $0] } ?? []))
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
        }
        switch action {
        case "click":
            let size = target.contentView?.bounds.size ?? .zero
            let point = NSPoint(x: .random(in: 0...max(1, size.width), using: &numbers), y: .random(in: 0...max(1, size.height), using: &numbers))
            // A control follows the mouse until it is let go.
            guard let down = event(.leftMouseDown, point), let up = event(.leftMouseUp, point) else { break }
            NSApplication.shared.postEvent(up, atStart: false)
            target.sendEvent(down)
        case "key":
            let key = pick(["\r", "\u{1b}", "\t", "a", " ", "\u{7f}", "é"])
            if let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: pick([[], [], .control, .option, .shift]), timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: key == "\r" ? 36 : key == "\u{1b}" ? 53 : 0) { target.sendEvent(event) }
        case "sheet":
            closeSheet()
            let view: AnyView?
            switch pick(0..<5) {
            case 0: view = AnyView(SettingsView(settings: state.settings))
            case 1: view = project.map { AnyView(EditProjectSheet(project: $0, settings: state.settings)) }
            case 2: view = session.map { AnyView(SessionInfoSheet(session: $0)) }
            case 3: view = session.flatMap { session in state.terminalSessions[session.id].map { AnyView(TranscriptSheet(session: $0, sessionInfo: session)) } }
            default: view = AnyView(WorktreeSheet(preselectedProjectId: project?.id))
            }
            guard let view else { break }
            let sheet = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 700, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            sheet.alphaValue = 0
            sheet.isReleasedWhenClosed = false
            sheet.contentView = NSHostingView(rootView: view.environmentObject(state))
            sheet.orderBack(nil)
            self.sheet = sheet
        case "resize": window.setContentSize(NSSize(width: .random(in: 300...2200, using: &numbers), height: .random(in: 200...1400, using: &numbers)))
        case "palette": state.showCommandPalette.toggle()
        case "search": state.showTerminalSearch.toggle(); state.terminalSearchQuery = pick(Self.names)
        default: pick([{ self.state.showSettings.toggle() }, { self.state.showNewWorktreeSheet.toggle() }, { self.state.showAddProjectSheet.toggle() }, { self.state.showCloseConfirmation = false }])()
        }
    }
}
