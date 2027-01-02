import AppKit
import SwiftUI
import Testing
@testable import Canopy

/// The view of a closed session stays for the length of its fade-out, and
/// SwiftUI may redraw it during that time. Nothing must come back to life.
@Suite("Closed sessions", .serialized)
@MainActor
struct ClosedSessionTests {
    private func makeState(sessions count: Int) -> (AppState, String) {
        let dir = NSTemporaryDirectory() + "canopy-closed-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let state = AppState(configDir: dir)
        state.settings.autoStartClaude = false
        state.settings.checkForUpdatesOnLaunch = false
        for index in 0..<count { state.createSession(name: "s\(index)", directory: dir) }
        return (state, dir)
    }

    /// Runs `body` with Canopy's real window content, in a window nobody sees.
    private func withWindow(_ state: AppState, _ body: () async throws -> Void) async rethrows {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1100, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWindow().environmentObject(state))
        window.orderBack(nil)
        try await body()
        window.contentView = nil
        window.orderOut(nil)
    }

    private func shellPid(_ terminal: TerminalSession?) -> pid_t {
        terminal?.terminalView?.process.shellPid ?? 0
    }

    private func waitForShell(_ state: AppState, _ id: UUID) async throws {
        for _ in 0..<200 where shellPid(state.terminalSessions[id]) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(shellPid(state.terminalSessions[id]) > 0)
    }

    @Test("Closing the session on screen does not open a new terminal for it", arguments: [false, true])
    func closingDoesNotReopen(withSplit: Bool) async throws {
        let (state, dir) = makeState(sessions: 2)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try await withWindow(state) {
            let id = try #require(state.activeSessionId)
            try await waitForShell(state, id)
            if withSplit {
                state.toggleSplitTerminal(for: id)
                try await Task.sleep(for: .milliseconds(400))
            }
            state.performCloseSession(id: id)
            try await Task.sleep(for: .milliseconds(900))

            #expect(Set(state.terminalSessions.keys).isSubset(of: Set(state.sessions.map(\.id))))
            #expect(state.splitTerminalSessions.isEmpty)
        }
        state.stopAllSessions()
    }

    @Test("A stopped terminal never starts another shell")
    func stoppedTerminalStaysStopped() async throws {
        let terminal = TerminalSession(id: UUID(), workingDirectory: NSTemporaryDirectory())
        terminal.environment = { ["HOME=\(NSTemporaryDirectory())", "PATH=/usr/bin:/bin", "TERM=xterm-256color"] }
        let frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        #expect(terminal.start(frame: frame).process.shellPid > 0)
        terminal.stop()
        #expect(terminal.start(frame: frame).process.shellPid == 0)
        #expect(!terminal.isRunning)
        terminal.stop()
    }
}

/// An Apple container is a VM of its own. Measured with `container` 1.8.0: it
/// keeps running, agent included, after a hangup, a SIGTERM, a SIGINT and a
/// SIGKILL of the `container run` in the terminal. Only its name stops it.
@Suite("Containers of closed sessions")
@MainActor
struct ClosedContainerTests {
    private func makeState() -> (AppState, SessionInfo, String) {
        let dir = NSTemporaryDirectory() + "canopy-container-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let state = AppState(configDir: dir)
        state.settings.sandboxBackend = .appleContainer
        state.agentEnvironment = AgentEnvironment(home: dir)
        let session = SessionInfo(name: "s", workingDirectory: dir)
        state.sessions = [session]
        return (state, session, dir)
    }

    /// What starts the container: the script, and what is typed after it.
    private func start(_ state: AppState, _ session: SessionInfo) throws -> String {
        #expect(state.prepareContainer(for: session) == nil)
        return try String(contentsOfFile: state.sandboxFiles(of: session.id).container, encoding: .utf8) + state.claudeCommand(for: session)
    }

    @Test func theContainerIsNamedAfterItsSession() throws {
        let (state, session, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let name = SandboxBackend.containerName(for: session.id)
        #expect(try start(state, session).contains(" --name \(name) "))
        #expect(name == "canopy-\(session.id.uuidString.lowercased())")
    }

    /// `container run` takes one name, and a person's own flags win.
    @Test func aNameInTheUsersFlagsIsLeftAlone() throws {
        let (state, session, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.containerFlags = "--memory 4g --name mine"
        let start = try start(state, session)
        #expect(start.contains("--name mine") && !start.contains(SandboxBackend.containerName(for: session.id)))
    }

    @Test func closingTheTabStopsItsContainer() {
        let (state, session, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var stopped: [String] = []
        let terminal = state.terminalSession(for: session)
        terminal.stopVM = { stopped.append($0.name) }
        terminal.vm = SessionVM(backend: .appleContainer, name: "canopy-x")
        state.performCloseSession(id: session.id)
        #expect(stopped == ["canopy-x"])
    }

    @Test func quittingStopsContainersToo() {
        let (state, session, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var stopped: [String] = []
        let terminal = state.terminalSession(for: session)
        terminal.stopVM = { stopped.append($0.name) }
        terminal.vm = SessionVM(backend: .appleContainer, name: "canopy-x")
        state.stopAllSessions()
        #expect(stopped == ["canopy-x"])
    }

    @Test func aTabWithoutAContainerStopsNone() {
        let (state, session, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var stopped: [String] = []
        state.terminalSession(for: session).stopVM = { stopped.append($0.name) }
        state.performCloseSession(id: session.id)
        #expect(stopped.isEmpty)
    }
}
