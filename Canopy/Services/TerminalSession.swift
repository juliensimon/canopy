import AppKit
import Darwin
import SwiftTerm

/// Manages one terminal session: a pseudo-terminal connected to a shell process.
@MainActor
final class TerminalSession: ObservableObject {
    let id: UUID
    let workingDirectory: String

    private(set) var terminalView: LocalProcessTerminalView?
    private var delegateHandler: TerminalDelegateHandler?

    @Published var isRunning = false
    @Published var title: String = ""
    @Published var processExited = false
    @Published var exitCode: Int32?
    /// What the tab shows. Change it through `setActivity` so nobody misses it.
    @Published private(set) var activity: SessionActivity = .idle
    /// What the agent last reported, or nil when nothing has been reported and
    /// `activity` is a guess from how quiet the terminal is.
    @Published private(set) var agentStatus: AgentStatus?

    /// Raw output capture for clipboard copy.
    private var rawOutput = Data()
    private let maxRawOutputSize = 500_000

    var hasCompletedSetup = false
    var onProcessExit: ((UUID) -> Void)?
    var onSessionFinished: ((UUID, String) -> Void)?
    /// Called after every change, with `agentStatus` already up to date.
    var onActivityChange: ((UUID, _ old: SessionActivity, _ new: SessionActivity) -> Void)?
    /// Called once the terminal has been quiet for `settleDelay`, unless the
    /// agent says it is still working.
    var onOutputSettled: ((UUID) -> Void)?
    var settleDelay: Duration = .seconds(2)
    private var idleTimer: Task<Void, Never>?
    private var justFinishedTimer: Task<Void, Never>?
    private var settleTimer: Task<Void, Never>?

    private var statusRecords = AgentStatusRecords()
    /// Set between an agent's goodbye and the shell prompt. What it prints in
    /// between ("Resume this session with…") is not work.
    private var agentIsLeaving = false

    /// Whether the shell itself is reading the terminal, so no program is
    /// running in front of it. False while there is no terminal.
    lazy var shellIsForeground: @MainActor () -> Bool = { [weak self] in
        guard let process = self?.terminalView?.process, process.childfd >= 0 else { return false }
        return tcgetpgrp(process.childfd) == process.shellPid
    }

    /// When this terminal session was opened in Canopy (for token counting).
    let openedAt = Date()

    /// The claude process this tab's `claudeSessionId` was adopted from.
    ///
    /// Deliberately not persisted: it is only meaningful while that process is
    /// alive, and this tab owns it for exactly as long as the tab lives.
    var adoptedClaudeProcess: ClaudeProcessIdentity?

    /// See `CanopySettings.disableAltScreen`. Captured at creation: the env
    /// is built once when the shell starts, so later settings changes only
    /// affect new sessions.
    let disableAltScreen: Bool

    /// Scrollback mode: reporting off so plain click-drag selects text.
    /// Fullscreen mode: reporting on — Claude Code's fullscreen UI is
    /// mouse-driven (clickable menus, Cmd+click links); Option-drag still
    /// selects text (#42).
    var allowMouseReporting: Bool { !disableAltScreen }

    init(id: UUID, workingDirectory: String, disableAltScreen: Bool = true) {
        self.id = id
        self.workingDirectory = workingDirectory
        self.disableAltScreen = disableAltScreen
    }

    func start(frame: CGRect) -> LocalProcessTerminalView {
        if let existing = terminalView {
            return existing
        }

        let view = WatchableTerminalView(frame: frame) { [weak self] data in
            self?.handleOutputData(data)
        }

        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1.0)
        view.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

        // Coupled to the alt-screen setting: see allowMouseReporting above.
        view.allowMouseReporting = allowMouseReporting

        // Let Option generate characters (e.g. brackets on non-US keyboards)
        // instead of acting as Meta/ESC prefix.
        view.optionAsMetaKey = false

        let handler = TerminalDelegateHandler(session: self)
        view.processDelegate = handler
        self.delegateHandler = handler

        Self.installStatusHandler(on: view.getTerminal()) { [weak self] payload in
            self?.handleStatusPayload(payload)
        }

        self.terminalView = view
        self.isRunning = true

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"

        _ = Self.closeOpenFilesInForkedShells
        view.startProcess(
            executable: shell,
            args: ["-l"],
            environment: buildEnvironment(),
            execName: shell,
            currentDirectory: workingDirectory
        )

        return view
    }

    /// Keeps Canopy's open files out of the shells it starts.
    ///
    /// SwiftTerm starts a shell with `forkpty`, which hands it every one of
    /// them. If one is the pipe of a `git` or `claude` running at that moment,
    /// the shell holds it open, and whoever reads that pipe waits for an end
    /// that only comes when the tab closes. (`Process` passes its children
    /// nothing but their own input and output.)
    ///
    /// Done in the new process, between the fork and the shell, because other
    /// threads open pipes at any moment: closing them beforehand leaves a gap.
    /// Only async-signal-safe calls are allowed there, so no allocation.
    private static let closeOpenFilesInForkedShells: Void = {
        pthread_atfork(nil, nil) {
            var fd = STDERR_FILENO + 1
            let end = getdtablesize()
            while fd < end {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                fd += 1
            }
        }
    }()

    func send(text: String) {
        guard let view = terminalView else { return }
        view.send(Array(text.utf8))
    }

    func sendCommand(_ command: String) {
        guard let view = terminalView else { return }
        let fd = view.process.childfd
        guard fd >= 0 else { return }
        let bytes = Array(command.utf8)
        guard !bytes.isEmpty else { return }
        // Write text first, then Enter after a delay so Claude Code's event loop
        // reads them as two separate read() batches. If they arrive together the
        // \r is treated as a soft newline (Shift+Enter) rather than submit.
        writeAll(fd: fd, bytes: bytes)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            // Re-check the view is still alive and on the same fd before writing Enter.
            guard terminalView?.process.childfd == fd else { return }
            writeAll(fd: fd, bytes: [0x0D])
        }
    }

    private func writeAll(fd: Int32, bytes: [UInt8]) {
        var slice = bytes[...]
        while !slice.isEmpty {
            let n = slice.withUnsafeBytes { ptr in
                Darwin.write(fd, ptr.baseAddress!, ptr.count)
            }
            if n > 0 {
                slice = slice.dropFirst(n)
            } else if n == -1 && (Darwin.errno == EINTR || Darwin.errno == EAGAIN) {
                continue
            } else {
                break
            }
        }
    }

    /// Returns the full session output as plain text with ANSI escape codes stripped.
    func getFullText() -> String {
        guard let text = String(data: rawOutput, encoding: .utf8) else { return "" }
        return Self.stripAnsiEscapes(text)
    }

    /// Strips ANSI escape sequences, OSC sequences, and control characters from terminal output.
    nonisolated static func stripAnsiEscapes(_ text: String) -> String {
        let esc = "\u{1b}"
        let bel = "\u{07}"
        var result = text
        // OSC sequences: ESC ] ... (ST | BEL)
        result = result.replacingOccurrences(
            of: "\(esc)\\][^\(bel)\(esc)]*(?:\(bel)|\(esc)\\\\)",
            with: "",
            options: .regularExpression
        )
        // CSI sequences: ESC [ ... (letter or @)
        result = result.replacingOccurrences(
            of: "\(esc)\\[[0-9;?]*[A-Za-z@]",
            with: "",
            options: .regularExpression
        )
        // Other ESC sequences: ESC ( ) > =
        result = result.replacingOccurrences(
            of: "\(esc)[()=>][^\(esc)]*",
            with: "",
            options: .regularExpression
        )
        // Remaining bare ESC + single char
        result = result.replacingOccurrences(
            of: "\(esc).",
            with: "",
            options: .regularExpression
        )
        // Carriage returns (terminal overwrites)
        result = result.replacingOccurrences(of: "\r", with: "")
        return result
    }

    /// Copies the full session output to the clipboard.
    func copyFullSessionToClipboard() {
        let text = getFullText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func stop() {
        // Kill the child (shell + claude) -- without this the process keeps
        // running (and an agent keeps working/spending) invisibly until the
        // app quits: the pty master stays retained by the pending read.
        terminalView?.terminate()
        terminalView = nil
        isRunning = false
    }

    // MARK: - Private

    func handleOutputData(_ data: Data) {
        rawOutput.append(data)
        if rawOutput.count > maxRawOutputSize {
            rawOutput.removeFirst(rawOutput.count - maxRawOutputSize)
        }

        // Before the visibility check: a prompt can be nothing but escape codes.
        let atPrompt = shellIsForeground()
        if atPrompt {
            // A killed agent never clears its own status.
            if agentStatus != nil { forgetAgentStatus() }
            agentIsLeaving = false
        }

        guard Self.containsVisibleContent(data) else { return }
        restartSettleTimer()

        // The guess below is only for programs that report nothing. Once one
        // has reported, its output says nothing new: a permission prompt keeps
        // redrawing while it waits.
        guard agentStatus == nil, !agentIsLeaving, !atPrompt else { return }
        // .needsInput is sticky here for the same reason.
        if activity != .needsInput {
            setActivity(.working)
        }
        restartIdleTimer()
    }

    /// Applies activity reported by `claude agents`, which outranks the
    /// PTY-silence heuristic but not what the agent says through the terminal.
    /// Cancels the pending timers so the two mechanisms cannot fight: without
    /// this, the 5-second timer would still fire `.justFinished` over an
    /// authoritative `.needsInput`.
    func setAuthoritativeActivity(_ newActivity: SessionActivity) {
        guard agentStatus == nil else { return }
        idleTimer?.cancel()
        justFinishedTimer?.cancel()
        setActivity(newActivity)
    }

    private func setActivity(_ newActivity: SessionActivity) {
        let old = activity
        guard newActivity != old else { return }
        activity = newActivity
        onActivityChange?(id, old, newActivity)
    }

    // MARK: - Agent status (OSC 7501)

    /// Answers and forwards OSC 7501 messages from `terminal`.
    ///
    /// The reply has to go out before this handler returns. Pi asks for status
    /// and device attributes together and gives up on status if the second is
    /// answered first, so hopping through a Task would lose it. SwiftTerm feeds
    /// on the main queue, which is what makes `assumeIsolated` true.
    static func installStatusHandler(
        on terminal: Terminal,
        _ handle: @escaping @MainActor (ArraySlice<UInt8>) -> String?
    ) {
        terminal.registerOscHandler(code: 7501) { [weak terminal] payload in
            if let reply = MainActor.assumeIsolated({ handle(payload) }) {
                terminal?.sendResponse(text: reply)
            }
        }
    }

    /// Applies one OSC 7501 message and returns the reply to send, if any.
    func handleStatusPayload(_ payload: ArraySlice<UInt8>) -> String? {
        guard let report = AgentStatusReport.parse(payload) else { return nil }
        if report == .query { return "\u{1b}]7501;?\u{1b}\\" }

        agentIsLeaving = report == .clear(id: "")
        statusRecords.apply(report)
        let status = statusRecords.effective
        // Agents repeat themselves when they redraw.
        if status != agentStatus {
            agentStatus = status
            idleTimer?.cancel()
            justFinishedTimer?.cancel()
            setActivity(SessionActivity(status))
            if status?.state == .done { startJustFinishedTimer() }
        }
        // A turn can end with no visible text after the report.
        if status?.state != .working { restartSettleTimer() }
        return nil
    }

    private func forgetAgentStatus() {
        statusRecords = AgentStatusRecords()
        agentStatus = nil
        justFinishedTimer?.cancel()
        setActivity(.idle)
    }

    /// Tooltip text. Says so when the activity is only a guess.
    var activityDescription: String {
        // "Just Finished" decays to idle while the report still reads "done".
        guard activity != .idle else { return activity.label }
        return agentStatus?.summary ?? "\(activity.label) (estimated)"
    }

    /// Returns true if data contains printable characters beyond terminal control sequences.
    nonisolated static func containsVisibleContent(_ data: Data) -> Bool {
        var i = data.startIndex
        while i < data.endIndex {
            let byte = data[i]
            // Skip ESC sequences
            if byte == 0x1B {
                i = data.index(after: i)
                guard i < data.endIndex else { return false }
                let next = data[i]
                if next == UInt8(ascii: "[") || next == UInt8(ascii: "]") || next == UInt8(ascii: ">") {
                    // CSI/OSC/DEC: skip until terminator
                    i = data.index(after: i)
                    while i < data.endIndex {
                        let c = data[i]
                        if next == UInt8(ascii: "]") {
                            // OSC terminates with BEL (0x07) or ST (ESC \)
                            if c == 0x07 { i = data.index(after: i); break }
                            // Left for the outer loop, which skips ESC \ whole.
                            if c == 0x1B { break }
                        } else if c >= 0x40 && c <= 0x7E {
                            // CSI terminates with a letter
                            i = data.index(after: i); break
                        }
                        i = data.index(after: i)
                    }
                } else {
                    // Two-char escape (e.g. ESC = or ESC >)
                    i = data.index(after: i)
                }
                continue
            }
            // Skip CR, LF, space, and common control chars
            if byte == 0x0D || byte == 0x0A || byte == 0x08 { i = data.index(after: i); continue }
            // Any printable ASCII or UTF-8 start byte → visible content
            if byte >= 0x21 && byte != 0x7F { return true }
            i = data.index(after: i)
        }
        return false
    }

    private func restartIdleTimer() {
        idleTimer?.cancel()
        idleTimer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if self.activity == .working {
                self.setActivity(.justFinished)
                self.onSessionFinished?(self.id, self.title)
                self.startJustFinishedTimer()
            }
        }
    }

    private func startJustFinishedTimer() {
        justFinishedTimer?.cancel()
        justFinishedTimer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if self.activity == .justFinished {
                self.setActivity(.idle)
            }
        }
    }

    private func restartSettleTimer() {
        settleTimer?.cancel()
        settleTimer = Task { @MainActor [weak self, settleDelay] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled, let self, self.agentStatus?.state != .working else { return }
            self.onOutputSettled?(self.id)
        }
    }

    func buildEnvironment() -> [String] {
        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        let parentEnv = ProcessInfo.processInfo.environment
        for key in ["SSH_AUTH_SOCK", "SSH_AGENT_PID", "DISPLAY", "TMPDIR"] {
            if let value = parentEnv[key] {
                env.append("\(key)=\(value)")
            }
        }
        // Claude Code ≥ 2.1.206 renders in the alternate screen buffer, where
        // SwiftTerm has no scrollback and disables its scroller. Opt out so
        // sessions keep native scrollback and the scroll bar (#40).
        if disableAltScreen {
            env.append("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1")
        }
        return env
    }

    func handleProcessExit(exitCode: Int32?) {
        self.isRunning = false
        self.processExited = true
        self.exitCode = exitCode
        // No prompt will follow to release it.
        if agentStatus != nil { forgetAgentStatus() }
        self.onProcessExit?(id)
    }

    func handleTitleChange(title: String) {
        self.title = title
    }
}

// MARK: - Session Activity

enum SessionActivity: String {
    case idle
    case working
    /// The agent is blocked waiting on the user -- a permission prompt, a
    /// question, a sign-in. Only ever set from what the agent reports, never
    /// guessed from the PTY, because a waiting prompt is indistinguishable
    /// from silence at the byte level.
    case needsInput
    /// The agent's last turn ended in an error, such as an API failure.
    case failed
    case justFinished

    init(_ status: AgentStatus?) {
        switch status?.state {
        case .idle, nil: self = .idle
        case .working: self = .working
        case .blocked: self = .needsInput
        case .error: self = .failed
        case .done: self = .justFinished
        }
    }

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .working: return "Working"
        case .needsInput: return "Needs Input"
        case .failed: return "Error"
        case .justFinished: return "Just Finished"
        }
    }
}

// MARK: - WatchableTerminalView

class WatchableTerminalView: LocalProcessTerminalView {
    private var onDataReceived: ((Data) -> Void)?

    init(frame: CGRect, onDataReceived: @escaping (Data) -> Void) {
        self.onDataReceived = onDataReceived
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let data = Data(slice)
        Task { @MainActor [onDataReceived] in
            onDataReceived?(data)
        }
        super.dataReceived(slice: slice)
    }
}

// MARK: - Delegate Handler

private class TerminalDelegateHandler: NSObject, LocalProcessTerminalViewDelegate, @unchecked Sendable {
    weak var session: TerminalSession?

    init(session: TerminalSession) {
        self.session = session
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        Task { @MainActor in
            session?.handleTitleChange(title: title)
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in
            session?.handleProcessExit(exitCode: exitCode)
        }
    }
}
