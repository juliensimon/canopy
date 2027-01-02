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
    /// Why this tab started nothing, in words for the user.
    @Published var launchRefusal: String?
    /// It would start with a token for Claude, which the person has to get.
    @Published var claudeTokenNeeded = false
    /// The sandbox this tab was started in. Nil until then.
    var runningSandbox: SandboxBackend?
    /// What the person added to Canopy's sandbox, as it was then.
    var runningAdditions: SandboxAdditions?
    /// What the shell is given. Replaced in tests, which would otherwise type
    /// into the user's own shell history.
    lazy var environment: () -> [String] = { [weak self] in self?.buildEnvironment() ?? [] }
    var onProcessExit: ((UUID) -> Void)?
    /// Called after every change, with `agentStatus` already up to date.
    var onActivityChange: ((UUID, _ old: SessionActivity, _ new: SessionActivity) -> Void)?
    /// Called once the terminal has been quiet for `settleDelay`, if anything
    /// since the last call could have started or changed a conversation.
    var onOutputSettled: ((UUID) -> Void)?
    var settleDelay: Duration = .seconds(2)
    private var idleTimer: Task<Void, Never>?
    private var justFinishedTimer: Task<Void, Never>?
    private var settleTimer: Task<Void, Never>?

    private var statusRecords = AgentStatusRecords()
    /// The program those records came from. They count only while it is in
    /// front: an agent that was killed never clears its status, and one that
    /// was suspended never repeats it when it comes back.
    private var reporter: TerminalForeground = .none
    /// What the reporter calls itself, and the conversation it says it is on.
    private var reportedName: String?
    private(set) var reportedConversationId: String?

    /// The name of the agent reading the terminal now, if it has given one.
    var agentInFront: String? {
        let front = foreground()
        return front == reporter && front != .shell ? reportedName : nil
    }

    /// The program in front, if it is an agent that has not said goodbye. After
    /// that, `ssh` or a script can still be there with a shell behind it.
    private var agentReader: TerminalForeground? {
        let front = foreground()
        guard front == reporter, front != .shell, reportedName != nil, statusRecords.effective != nil else { return nil }
        return front
    }

    /// Set between an agent's goodbye and the shell prompt. What it prints in
    /// between ("Resume this session with…") is not work.
    private var agentIsLeaving = false
    /// The current stretch of unreported output, first byte to last.
    private var guessedWork: (start: Date, end: Date)?
    /// Conversations start and change because someone pressed Return, or
    /// because an agent has just appeared. Anything else a terminal prints is
    /// not worth asking about.
    private var conversationMayHaveChanged = false

    /// When the agent last worked, from its first report to the one that ended
    /// it. Waiting for an answer is part of it.
    private(set) var lastTurn: ClosedRange<Date>?
    private var turnStart: Date?

    /// Who is reading the terminal right now. Replaced in tests.
    lazy var foreground: @MainActor () -> TerminalForeground = { [weak self] in
        guard let process = self?.terminalView?.process, process.childfd >= 0 else { return .none }
        let group = tcgetpgrp(process.childfd)
        // `exec claude` puts an agent where the shell was.
        return group == process.shellPid && Self.isShell(group) ? .shell : .program(group)
    }

    private static let shellNames: Set<String> = {
        let listed = (try? String(contentsOfFile: "/etc/shells", encoding: .utf8)) ?? ""
        let paths = listed.split(separator: "\n").filter { $0.hasPrefix("/") }.map(String.init)
            + [ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"]
        // Often started from .zshrc without being listed.
        return Set(paths.map { ($0 as NSString).lastPathComponent }).union(["fish", "nu"])
    }()

    private static func isShell(_ pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        // Unreadable: the plain case is far likelier than an exec'd agent.
        guard length > 0 else { return true }
        let path = String(decoding: buffer.prefix(Int(length)).map(UInt8.init(bitPattern:)), as: UTF8.self)
        return shellNames.contains((path as NSString).lastPathComponent)
    }

    func noteReturnPressed() {
        conversationMayHaveChanged = true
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

    private var hasStopped = false

    /// The VM this tab's agent runs in, when it runs in one. Ending the
    /// command in the terminal does not end the VM.
    var vm: SessionVM?

    /// Replaced in tests.
    var stopVM: (SessionVM) -> Void = { SandboxChecker.stop($0) }

    func start(frame: CGRect) -> LocalProcessTerminalView {
        if let existing = terminalView {
            return existing
        }

        let view = WatchableTerminalView(frame: frame, onReturnPressed: { [weak self] in
            self?.noteReturnPressed()
        }, onDataReceived: { [weak self] data in
            self?.handleOutputData(data)
        })

        // A closed session's view can be drawn again while it fades out. That
        // must not open a new shell, which nothing would ever close.
        guard !hasStopped else { return view }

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
        Self.refuseClipboardReads(on: view)

        self.terminalView = view
        self.isRunning = true

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"

        _ = Self.closeOpenFilesInForkedShells
        view.startProcess(
            executable: shell,
            args: ["-l"],
            environment: environment(),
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

    /// - Parameter agent: no Return if this one is not reading any more by then.
    func sendCommand(_ command: String, onlyTo agent: TerminalForeground? = nil) {
        guard let view = terminalView else { return }
        let fd = view.process.childfd
        guard fd >= 0 else { return }
        let bytes = Array(command.utf8)
        guard !bytes.isEmpty else { return }
        // Write text first, then Enter after a delay. An agent takes an Enter that
        // arrives with text, or within 120 ms of it in Codex, for part of a
        // paste: it adds a line instead of submitting.
        writeAll(fd: fd, bytes: bytes)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            // Re-check the view is still alive and on the same fd before writing Enter.
            guard terminalView?.process.childfd == fd, agent == nil || agent == agentReader else { return }
            noteReturnPressed()
            writeAll(fd: fd, bytes: [0x0D])
        }
    }

    /// Sends text to the agent in front, several lines as one paste. Without an
    /// agent it does nothing and returns false: a shell would run the text.
    func sendPrompt(_ text: String) -> Bool {
        guard let view = terminalView, let agent = agentReader else { return false }
        var text = WatchableTerminalView.pasteable(text)
        if text.contains("\n"), view.getTerminal().bracketedPasteMode { text = "\u{1b}[200~" + text + "\u{1b}[201~" }
        sendCommand(text, onlyTo: agent)
        return true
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
        // Repairs what is not UTF-8 instead of giving up: the cut at the
        // maximum size can fall inside a character.
        Self.stripAnsiEscapes(String(decoding: rawOutput, as: UTF8.self))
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
        hasStopped = true
        if let vm { stopVM(vm) }
        vm = nil
        if let process = terminalView?.process { Self.hangUp(process) }
        terminalView?.terminate()
        terminalView = nil
        isRunning = false
        idleTimer?.cancel()
        justFinishedTimer?.cancel()
        settleTimer?.cancel()
    }

    /// Ends the shell and whatever runs in front of it, the way closing a
    /// terminal window does. Otherwise an agent keeps working, and spending,
    /// unseen until the app quits.
    ///
    /// SwiftTerm's `terminate()` is not enough. It sends SIGTERM, which an
    /// interactive shell ignores, and its pending read keeps the terminal open,
    /// so no hangup follows by itself. A shell that gets one passes it on to
    /// its jobs, suspended ones too, but not to those started with `nohup`.
    private static func hangUp(_ process: LocalProcess) {
        let shell = process.shellPid
        guard shell > 0, process.childfd >= 0 else { return }
        let program = tcgetpgrp(process.childfd)
        kill(shell, SIGHUP)

        Task.detached {
            try? await Task.sleep(for: .seconds(5))
            // Still in this terminal's session, so the ids have not been reused.
            if program > 1, getsid(program) == shell { kill(-program, SIGKILL) }
            if getsid(shell) == shell { kill(shell, SIGKILL) }
            try? await Task.sleep(for: .milliseconds(200))
            waitpid(shell, nil, WNOHANG)    // SwiftTerm stopped watching it
        }
    }

    // MARK: - Private

    func handleOutputData(_ data: Data) {
        rawOutput.append(data)
        if rawOutput.count > maxRawOutputSize {
            rawOutput.removeFirst(rawOutput.count - maxRawOutputSize)
        }

        // Before the visibility check: a prompt can be nothing but escape codes.
        let front = foreground()
        showStatus()
        if front != reporter { agentIsLeaving = false }

        guard Self.containsVisibleContent(data) else { return }
        // Not restarted mid-turn: a question raised just before the turn began
        // must not wait for its end.
        if agentStatus?.state != .working { restartSettleTimer() }

        // The guess below is only for programs that report nothing. Once one
        // has reported, its output says nothing new: a permission prompt keeps
        // redrawing while it waits.
        guard agentStatus == nil, !agentIsLeaving, front != .shell else { return }
        let now = Date()
        guessedWork = (activity == .working ? guessedWork?.start ?? now : now, now)
        setActivity(.working)
        restartIdleTimer()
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
        guard var report = AgentStatusReport.parse(payload) else { return nil }
        if report == .query { return "\u{1b}]7501;?\u{1b}\\" }

        // A program's last words can be read after the shell is back in front.
        // They are still its own, not the shell's.
        let front = foreground()
        if front != reporter, front != .shell || reporter == .none {
            statusRecords = AgentStatusRecords()
            reporter = front
            reportedName = nil
            reportedConversationId = nil
        }

        // OpenCode never says "done". Its work just stops.
        if case .update(id: "", let status) = report, status.state == .idle,
           status.app == OpenCodeAdapter().reportedName, [.working, .done].contains(agentStatus?.state) {
            report = .update(id: "", AgentStatus(state: .done, reason: nil, message: nil, app: status.app))
        }

        agentIsLeaving = report == .clear(id: "")
        statusRecords.apply(report)
        if agentStatus == nil { conversationMayHaveChanged = true }
        let wasWorking = agentStatus?.state == .working
        if case .update(let id, let status) = report { noteReporter(id: id, status) }
        show(statusRecords.effective)
        // Codex and Pi create a conversation during its first turn. Claude has
        // one from the start, and asking it means starting a program.
        if wasWorking, agentStatus?.state != .working, reportedName != ClaudeAdapter().reportedName {
            conversationMayHaveChanged = true
        }
        // A turn can end with no visible text after the report.
        if agentStatus?.state != .working { restartSettleTimer() }
        return nil
    }

    private func noteReporter(id: String, _ status: AgentStatus) {
        if let name = status.app { reportedName = name }
        // OpenCode names its conversation here. Codex uses the same field for
        // other things, such as `startup/trust`.
        let openCode = OpenCodeAdapter()
        if status.app == openCode.reportedName, openCode.isValidId(id), id != reportedConversationId {
            reportedConversationId = id
            conversationMayHaveChanged = true
        }
    }

    /// Shows the reported status while the program it came from is in front,
    /// and nothing otherwise.
    private func showStatus() {
        let front = foreground()
        let isInFront = front == reporter && front != .shell
        // `codex exec` says "done" and exits at once. Let the checkmark run its
        // few seconds; its timer calls this again.
        if !isInFront, agentStatus?.state == .done { return }
        show(isInFront ? statusRecords.effective : nil)
    }

    private func show(_ status: AgentStatus?) {
        guard status != agentStatus else { return }
        agentStatus = status
        if [.working, .blocked].contains(status?.state) {
            turnStart = turnStart ?? Date()
        } else if let start = turnStart {
            lastTurn = start...max(start, Date())
            turnStart = nil
        }
        idleTimer?.cancel()
        justFinishedTimer?.cancel()
        setActivity(SessionActivity(status))
        if status?.state == .done { startJustFinishedTimer() }
    }

    /// Lets programs write the clipboard, which is how Claude Code copies, but
    /// not read it. SwiftTerm answers a read with whatever is on it, passwords
    /// included, and a file printed with `cat` is enough to ask.
    static func refuseClipboardReads(on view: TerminalView) {
        view.getTerminal().registerOscHandler(code: 52) { [weak view] payload in
            guard let view, let separator = payload.firstIndex(of: UInt8(ascii: ";")),
                  let content = Data(base64Encoded: Data(payload[payload.index(after: separator)...]))
            else { return }
            view.terminalDelegate?.clipboardCopy(source: view, content: content)
        }
    }

    /// Tooltip text. Says so when the activity is only a guess.
    var activityDescription: String {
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
            guard self.activity == .working else { return }
            // One burst is a command answering or tmux redrawing its clock, not
            // a turn that ended.
            if let work = self.guessedWork, work.end.timeIntervalSince(work.start) >= 1 {
                self.setActivity(.justFinished)
                self.startJustFinishedTimer()
            } else {
                self.setActivity(.idle)
            }
        }
    }

    private func startJustFinishedTimer() {
        justFinishedTimer?.cancel()
        justFinishedTimer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self.statusRecords.markFinishesSeen()
            self.agentStatus = nil
            self.showStatus()
            if self.activity == .justFinished { self.setActivity(.idle) }
        }
    }

    private func restartSettleTimer() {
        settleTimer?.cancel()
        settleTimer = Task { @MainActor [weak self, settleDelay] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled, let self else { return }
            // A goodbye ends here at the latest. Over ssh no prompt says so.
            self.agentIsLeaving = false
            guard self.conversationMayHaveChanged else { return }
            self.conversationMayHaveChanged = false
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
        // One server for all its windows would hide which conversation is in
        // which tab, and would be outside a tab's sandbox.
        env.append("VIBE_EXPERIMENTAL_SHARED_APP_SERVER=0")
        return env
    }

    func handleProcessExit(exitCode: Int32?) {
        self.isRunning = false
        self.processExited = true
        self.exitCode = exitCode
        // No prompt will follow to release it.
        statusRecords = AgentStatusRecords()
        show(nil)
        self.onProcessExit?(id)
    }

    func handleTitleChange(title: String) {
        self.title = title
    }
}

// MARK: - Foreground

enum TerminalForeground: Equatable {
    /// No terminal, or its shell is gone.
    case none
    /// The shell is at its prompt.
    case shell
    /// The process group of whatever is running.
    case program(pid_t)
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
    private var onReturnPressed: (() -> Void)?

    init(
        frame: CGRect, onReturnPressed: @escaping () -> Void, onDataReceived: @escaping (Data) -> Void
    ) {
        self.onDataReceived = onDataReceived
        self.onReturnPressed = onReturnPressed
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if data.contains(0x0D) { onReturnPressed?() }
        super.send(source: source, data: data)
    }

    /// Replaced in tests.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var revealFile: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var pasteboard = NSPasteboard.general

    /// The program decides where a link goes, whatever its text says. Web and
    /// mail links open. Files are only shown in Finder, because opening one
    /// could start a program. Anything else does nothing.
    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        let url = URL(string: link)
        switch url?.scheme?.lowercased() {
        case "http", "https", "mailto": url.map(openURL)
        case "file": url.flatMap { Self.existingFile($0.path) }.map(revealFile)
        default: Self.existingFile(link).map(revealFile)
        }
    }

    /// The file at an absolute path, which may end in a line and column.
    private static func existingFile(_ path: String) -> URL? {
        let path = (path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return nil }
        return [path, path.replacing(#/:\d+(:\d+)?$/#, with: "")]
            .first { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Pasted text can hold the code that ends a paste, and what follows would
    /// then count as typed. So no control characters, except tab and newline.
    override func paste(_ sender: Any) {
        let text = Self.pasteable(pasteboard.string(forType: .string) ?? "")
        unmarkText()
        guard getTerminal().bracketedPasteMode else {
            return insertText(text, replacementRange: NSRange(location: 0, length: 0))
        }
        send(txt: "\u{1b}[200~" + text + "\u{1b}[201~")
    }

    nonisolated static func pasteable(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(lines.unicodeScalars.filter {
            $0 == "\t" || $0 == "\n" || $0.properties.generalCategory != .control
        }))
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
