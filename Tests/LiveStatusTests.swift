import Testing
import Foundation
import AppKit
import Combine
import SwiftTerm
@testable import Canopy

/// How a terminal session turns what an agent reports into what the tab shows.
///
/// A report always beats the old "five quiet seconds means finished" guess,
/// and the guess must still work for anything that reports nothing.
@Suite("Live status")
@MainActor
final class LiveStatusTests {

    private let session: TerminalSession
    private var changes: [SessionActivity] = []
    private var settled = 0

    init() {
        session = TerminalSession(id: UUID(), workingDirectory: NSTemporaryDirectory())
        session.onActivityChange = { [weak self] _, _, new in self?.changes.append(new) }
        session.onOutputSettled = { [weak self] _ in self?.settled += 1 }
    }

    @discardableResult
    private func report(_ payload: String) -> String? {
        session.handleStatusPayload(Array(payload.utf8)[...])
    }

    private func output(_ text: String) { session.handleOutputData(Data(text.utf8)) }

    /// Polls rather than sleeping for a fixed time, so a loaded machine makes
    /// the test slower instead of red.
    private func wait(_ seconds: Double, for condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - Reports

    /// Agents say nothing at all until this is answered.
    @Test func queryIsAnswered() {
        #expect(report("?") == "\u{1b}]7501;?\u{1b}\\")
        #expect(report("state=idle") == nil)
    }

    @Test func reportsDriveActivity() {
        report("state=working")
        #expect(session.activity == .working)
        report("state=blocked:kind=permission")
        #expect(session.activity == .needsInput)
        report("state=error")
        #expect(session.activity == .failed)
        report("state=idle")
        #expect(session.activity == .idle)
        #expect(changes == [.working, .needsInput, .failed, .idle])
    }

    @Test func doneShowsAsJustFinished() {
        report("state=working")
        report("state=done")
        #expect(session.activity == .justFinished)
    }

    /// The change callback is where a notification reads its text, so the
    /// status has to be in place before the callback runs.
    @Test func statusIsReadableFromTheChangeCallback() {
        var seen: String?
        session.onActivityChange = { [session] _, _, _ in seen = session.agentStatus?.summary }
        report("state=blocked:kind=question")
        #expect(seen == "Has a question")
    }

    /// A permission prompt keeps redrawing while it waits. Those bytes are not
    /// progress.
    @Test func outputNeverOverridesAReport() {
        report("state=blocked")
        output("redraw")
        #expect(session.activity == .needsInput)
        report("state=idle")
        output("typing")
        #expect(session.activity == .idle)
    }

    /// The agent's first bytes can start the five-second guess before its first
    /// report. A long silent turn must not then be called finished.
    @Test func aReportCancelsTheSilenceTimer() async throws {
        output("starting")
        report("state=working")
        try await Task.sleep(for: .milliseconds(5300))
        #expect(session.activity == .working)
    }

    /// Agents repeat themselves when they redraw. One prompt, one notification.
    @Test func repeatedReportChangesNothing() {
        report("state=blocked:kind=permission")
        report("state=blocked:kind=permission")
        #expect(changes == [.needsInput])
    }

    /// After the checkmark decays, the same "done" arriving again must not
    /// announce a second finish.
    @Test func repeatedDoneDoesNotFinishTwice() async throws {
        report("state=working")
        report("state=done")
        #expect(try await wait(15) { session.activity == .idle })
        #expect(session.activityDescription == "Idle")
        report("state=done")
        #expect(changes == [.working, .justFinished, .idle])
    }

    @Test func malformedReportLeavesTheStatusStanding() {
        report("state=blocked")
        report("state=nonsense")
        #expect(session.activity == .needsInput)
    }

    // MARK: - The agent goes away

    /// A killed agent never says goodbye. Without this the tab stays amber for
    /// the rest of the app's life.
    @Test func releasesStatusWhenShellReturns() {
        report("state=blocked")
        session.shellIsForeground = { true }
        output("$ ")
        #expect(session.activity == .idle)
        #expect(session.agentStatus == nil)
    }

    /// No prompt follows when the shell itself dies.
    @Test func releasesStatusWhenTheShellExits() {
        report("state=blocked")
        session.handleProcessExit(exitCode: 1)
        #expect(session.activity == .idle)
        #expect(session.agentStatus == nil)
    }

    /// Shell integrations wrap the prompt in OSC codes, and some prompts print
    /// nothing else in that chunk.
    @Test func aPromptMadeOnlyOfEscapeCodesStillReleases() {
        report("state=blocked")
        session.shellIsForeground = { true }
        output("\u{1b}]133;A\u{1b}\\")
        #expect(session.activity == .idle)
    }

    /// Claude prints "Resume this session with…" after it clears its status.
    /// Reading that as work would notify "Session finished" five seconds after
    /// you quit it yourself.
    @Test func outputAtTheShellPromptIsNotWork() {
        report("state=idle")
        report("state=clear")
        session.shellIsForeground = { true }
        output("Resume this session with")
        #expect(session.activity == .idle)
        #expect(!changes.contains(.working))
    }

    /// The same text, read while the quitting agent is still the foreground
    /// program: it says goodbye first and exits a moment later.
    @Test func outputWhileTheAgentIsLeavingIsNotWork() {
        report("state=idle")
        report("state=clear")
        output("Resume this session with")
        #expect(session.activity == .idle)
        #expect(changes.isEmpty)
    }

    /// Leaving ends at the prompt. The next program is its own story.
    @Test func theNextProgramIsTrackedAfterAnAgentLeft() {
        report("state=clear")
        session.shellIsForeground = { true }
        output("$ ")
        session.shellIsForeground = { false }
        output("compiling")
        #expect(session.activity == .working)
    }

    /// Codex clears one finished approval and carries on. That is not leaving.
    @Test func clearingASubRecordIsNotLeaving() {
        report("state=blocked:id=approval")
        report("state=clear:id=approval")
        #expect(session.activity == .idle)
        output("running the command")
        #expect(session.activity == .working)
    }

    // MARK: - No reports

    @Test func silenceRuleStillWorksWithoutReports() {
        output("output")
        #expect(session.activity == .working)
        #expect(session.activityDescription == "Working (estimated)")
    }

    // MARK: - Description

    @Test func descriptionUsesTheReport() {
        report("state=blocked:kind=permission:msg=\(Data("approve Bash: ls".utf8).base64EncodedString())")
        #expect(session.activityDescription == "Needs permission: approve Bash: ls")
    }

    @Test func idleIsNeverCalledEstimated() {
        #expect(session.activityDescription == "Idle")
    }

    // MARK: - Output settling

    @Test func outputSettlesOnce() async throws {
        session.settleDelay = .milliseconds(50)
        output("one")
        output("two")
        output("three")
        #expect(try await wait(15) { settled > 0 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(settled == 1)
    }

    @Test func doesNotSettleMidTurn() async throws {
        session.settleDelay = .milliseconds(50)
        report("state=working")
        output("thinking")
        try await Task.sleep(for: .milliseconds(300))
        #expect(settled == 0)
    }

    /// The report that ends a turn can arrive with no visible text after it.
    @Test func settlesAfterTheTurnEnds() async throws {
        session.settleDelay = .milliseconds(50)
        report("state=working")
        output("answer")
        report("state=done")
        #expect(try await wait(15) { settled == 1 })
    }

    // MARK: - Status bar

    @Test func summaryLeadsWithWhatNeedsYou() {
        #expect(StatusBar.summaryText(working: 2, needsInput: 1, failed: 1, total: 5)
            == "1 needs input, 1 error, 2 working, 1 idle")
        #expect(StatusBar.summaryText(working: 0, needsInput: 0, failed: 2, total: 2) == "2 errors")
        #expect(StatusBar.summaryText(working: 0, needsInput: 0, failed: 0, total: 3) == "3 sessions")
    }

    /// The status bar counts every session but watches only AppState. Without
    /// a nudge it kept the old count until something unrelated changed.
    @Test func anActivityChangeRedrawsWhatCountsSessions() {
        let state = AppState(configDir: NSTemporaryDirectory() + "canopy-test-\(UUID().uuidString)")
        state.settings.notifyOnNeedsInput = false
        let info = SessionInfo(name: "s", workingDirectory: "/tmp/wt-bar")
        state.sessions.append(info)
        let terminal = state.terminalSession(for: info)
        var redraws = 0
        let watcher = state.objectWillChange.sink { redraws += 1 }
        defer { watcher.cancel() }

        _ = terminal.handleStatusPayload(Array("state=blocked".utf8)[...])

        #expect(redraws == 1)
    }

    // MARK: - Visible content

    /// An OSC can end in BEL or in ESC \. Only BEL used to be recognised, so
    /// text after the other ending was invisible to every rule above.
    @Test func textAfterAnOSCIsVisibleWhicheverWayItEnds() {
        #expect(TerminalSession.containsVisibleContent(Data("\u{1b}]0;title\u{07}text".utf8)))
        #expect(TerminalSession.containsVisibleContent(Data("\u{1b}]0;title\u{1b}\\text".utf8)))
        #expect(!TerminalSession.containsVisibleContent(Data("\u{1b}]0;title\u{1b}\\".utf8)))
    }

    // MARK: - Through the real terminal

    /// Records what the terminal sends back to the program.
    private final class SentText: NSObject, TerminalViewDelegate {
        var text = ""
        func send(source: TerminalView, data: ArraySlice<UInt8>) { text += String(decoding: data, as: UTF8.self) }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    /// Pi asks for status and device attributes together, and gives up on
    /// status if the second is answered first. So the reply cannot hop through
    /// a Task.
    @Test func replyPrecedesDeviceAttributes() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        let sent = SentText()
        view.terminalDelegate = sent
        TerminalSession.installStatusHandler(on: view.getTerminal()) { [session] in
            session.handleStatusPayload($0)
        }

        view.feed(text: "\u{1b}]7501;?\u{1b}\\\u{1b}[c")

        #expect(sent.text.hasPrefix("\u{1b}]7501;?\u{1b}\\\u{1b}["))
    }

    /// A shell that inherits Canopy's open files keeps them open for as long
    /// as the tab lives. If one is the pipe of a `git` or `claude` that was
    /// running when the tab opened, whoever reads that pipe waits until the
    /// tab is closed.
    @Test func theShellInheritsNoOpenFiles() async throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading.fileDescriptor
        #expect(fcntl(reader, F_SETFL, O_NONBLOCK) == 0)

        _ = session.start(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        defer { session.stop() }
        try pipe.fileHandleForWriting.close()

        // 0 is end of file. -1 (EAGAIN) means someone still holds the other end.
        var byte: UInt8 = 0
        #expect(try await wait(15) { read(reader, &byte, 1) == 0 })
        #expect(session.terminalView?.process.running == true, "the shell has to outlive the check")
    }

    /// The whole path: a program in a real shell reports that it is blocked,
    /// then ends without clearing it.
    @Test func realShellReportsThenReturns() async throws {
        _ = session.start(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        defer { session.stop() }
        #expect(try await wait(15) { session.shellIsForeground() && settled > 0 }, "shell never became ready")

        session.sendCommand(#"/bin/sh -c 'printf "\033]7501;state=blocked:kind=permission\007"; sleep 2'"#)

        #expect(try await wait(15) { session.activity == .needsInput }, "report never arrived")
        #expect(try await wait(15) { session.agentStatus == nil }, "status outlived the program")
        #expect(session.activity == .idle)
    }
}
