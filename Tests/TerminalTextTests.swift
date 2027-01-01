import Testing
import AppKit
import SwiftUI
import SwiftTerm
@testable import Canopy

/// What the terminal shows is written by programs and by files they print, and
/// what is pasted comes from web pages. None of it may crash the app, run a
/// command or open a program.
@Suite("Terminal text")
@MainActor
struct TerminalTextTests {

    private func makeSession() -> TerminalSession {
        let session = TerminalSession(id: UUID(), workingDirectory: NSTemporaryDirectory())
        session.environment = { ["HOME=\(NSTemporaryDirectory())", "PATH=/usr/bin:/bin", "TERM=xterm-256color"] }
        return session
    }

    // MARK: - Captured output

    /// The cut at 500 KB can fall inside a character. That used to throw the
    /// whole text away, so search, the transcript and Copy all came back empty.
    @Test(arguments: 0..<5) func longOutputIsNeverBlank(offset: Int) {
        let session = makeSession()
        session.handleOutputData(Data(String(repeating: "é─", count: 120_000).utf8))
        session.handleOutputData(Data((String(repeating: "x", count: offset) + "the end").utf8))
        let text = session.getFullText()
        #expect(text.hasSuffix("the end"))
        #expect(text.count > 190_000)
    }

    @Test func oneStrayByteDoesNotHideTheRest() {
        let session = makeSession()
        session.handleOutputData(Data("before ".utf8) + [0xFF] + Data(" after".utf8))
        #expect(session.getFullText().hasPrefix("before "))
        #expect(session.getFullText().hasSuffix(" after"))
    }

    // MARK: - The search bar

    private final class Switch: ObservableObject { @Published var isOn = true }

    private struct Bar: View {
        @ObservedObject var show: Switch
        let session: TerminalSession
        let query: String
        var body: some View {
            if show.isOn { TerminalSearchBar(terminalSession: session, isVisible: $show.isOn, initialQuery: query) }
        }
    }

    private func wait(for condition: () -> Bool) async throws -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The cleanup used to sit in the view that closing removes.
    @Test func closingSearchClearsTheHighlight() async throws {
        let session = makeSession()
        defer { session.stop() }
        let view = session.start(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        view.feed(text: "one error here\r\n")
        session.handleOutputData(Data("one error here\n".utf8))

        let show = Switch()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Bar(show: show, session: session, query: "error"))
        defer { window.close() }

        #expect(try await wait { view.getSelection() == "error" })
        show.isOn = false
        #expect(try await wait { view.getSelection() == nil })
    }

    /// A key nobody takes would beep.
    private final class SilentWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override func noResponder(for eventSelector: Selector) {}
    }

    /// The keys the README promises.
    @Test func keysMoveThroughTheMatches() async throws {
        let session = makeSession()
        defer { session.stop() }
        let view = session.start(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        view.feed(text: "\u{1b}[2J\u{1b}[H" + (1...4).map { "zebra \($0)\r\n" }.joined())

        let show = Switch()
        let window = SilentWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Bar(show: show, session: session, query: "zebra"))
        defer { window.close() }
        #expect(try await wait { view.getSelection() == "zebra" })

        func field(in view: NSView?) -> NSTextField? {
            (view as? NSTextField) ?? view?.subviews.lazy.compactMap { field(in: $0) }.first
        }
        window.makeFirstResponder(try #require(field(in: window.contentView)))
        let first = view.selection.start.row
        func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        try press("\r", 36)
        #expect(try await wait { view.selection.start.row == first + 1 }, "Return")
        try press("\r", 36)
        #expect(try await wait { view.selection.start.row == first + 2 }, "Return again")
        try press("\r", 36, .shift)
        #expect(try await wait { view.selection.start.row == first + 1 }, "Shift-Return")
        try press("\u{F701}", 125, [.function, .numericPad])
        #expect(try await wait { view.selection.start.row == first + 2 }, "Down")
        try press("\u{F700}", 126, [.function, .numericPad])
        #expect(try await wait { view.selection.start.row == first + 1 }, "Up")
        try press("\u{1b}", 53)
        #expect(try await wait { !show.isOn }, "Escape")
    }

    /// `İ` is longer in lowercase, so a position found in the lowercased line
    /// could fall past the end of the real one.
    @Test func searchSurvivesLettersThatGrow() async throws {
        let session = makeSession()
        defer { session.stop() }
        let view = session.start(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        let line = "İstanbul İzmir İİİ error\r\n"
        view.feed(text: line)
        session.handleOutputData(Data(line.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Bar(show: Switch(), session: session, query: "error"))
        defer { window.close() }
        #expect(try await wait { view.getSelection() == "error" })
    }

    // MARK: - Matches

    private func makeView(_ text: String = "", cols: Int = 40, rows: Int = 10) -> Typed {
        let view = Typed(frame: CGRect(x: 0, y: 0, width: 800, height: 400), onReturnPressed: {}, onDataReceived: { _ in })
        view.resize(cols: cols, rows: rows)
        view.feed(text: text)
        return view
    }

    /// The line the highlight is really on.
    private func highlighted(_ view: TerminalView) -> String? {
        guard view.selectionActive, let line = view.getTerminal().getScrollInvariantLine(
            row: view.selection.start.row + view.getTerminal().buffer.totalLinesTrimmed) else { return nil }
        return line.translateToString(trimRight: true)
    }

    @Test func previousGoesBack() {
        let view = makeView((1...5).map { "error \($0)\r\n" }.joined())
        var search = TerminalSearch()
        search.find("ERROR", in: view, captured: "")
        #expect(search.matches.map(\.snippet) == (1...5).map { "error \($0)" })
        #expect(search.index == 0 && highlighted(view) == "error 1")
        for (step, expected) in [(1, 1), (1, 2), (-1, 1), (-1, 0), (-1, 4), (1, 0)] {
            search.move(by: step, in: view, captured: "")
            #expect(search.index == expected)
            #expect(highlighted(view) == "error \(expected + 1)")
            #expect(view.getSelection() == "error")
        }
    }

    @Test func clickingAMatchGoesToIt() {
        let view = makeView((1...5).map { "error \($0)\r\n" }.joined())
        var search = TerminalSearch()
        search.find("error", in: view, captured: "")
        search.show(3, in: view, captured: "")
        #expect(search.index == 3 && highlighted(view) == "error 4")
        search.show(9, in: view, captured: "")
        #expect(search.index == 3)
    }

    /// An agent keeps writing while you search. The next match is the one after
    /// the one you were on, whatever was added below or dropped at the top.
    @Test(arguments: [false, true]) func newOutputDoesNotLoseYourPlace(mouseReporting: Bool) {
        let view = makeView((0..<20).map { "error \($0)\r\n" }.joined())
        view.allowMouseReporting = mouseReporting
        view.changeScrollback(30)
        var search = TerminalSearch()
        search.find("error", in: view, captured: "")
        search.show(15, in: view, captured: "")
        view.feed(text: (20..<32).map { "error \($0)\r\n" }.joined())
        search.move(by: 1, in: view, captured: "")
        #expect(search.matches[search.index].snippet == "error 16")
        #expect(highlighted(view) == "error 16")

        // Now the match itself is gone.
        view.feed(text: (32..<60).map { "error \($0)\r\n" }.joined())
        let first = search.matches[0].snippet
        search.move(by: 1, in: view, captured: "")
        #expect(search.index == 0)
        #expect(search.matches[0].snippet != first)
    }

    /// The terminal keeps 500 lines, the capture far more. What only the
    /// capture has can be listed, and nothing may look selected.
    @Test func textTheTerminalLetGoIsStillFound() {
        let view = makeView("nothing here\r\n")
        var search = TerminalSearch()
        search.find("error", in: view, captured: "İİİ an error\nfine\nerror two\n")
        #expect(!search.isInTerminal)
        #expect(search.matches.map(\.snippet) == ["İİİ an error", "error two"])
        search.move(by: -1, in: view, captured: "İİİ an error\nfine\nerror two\n")
        #expect(search.index == 1)
        #expect(view.getSelection() == nil)

        search.find("here", in: view, captured: "here\nhere\n")
        #expect(search.isInTerminal && search.matches.count == 1)
        search.find("", in: view, captured: "x")
        #expect(search.matches.isEmpty && view.getSelection() == nil)
    }

    @Test func longLinesAreShortenedAroundTheMatch() {
        let view = makeView(String(repeating: "a", count: 100) + "error" + String(repeating: "b", count: 100) + "\r\n")
        var search = TerminalSearch()
        search.find("error", in: view, captured: "")
        #expect(search.matches.map(\.snippet) == ["…" + String(repeating: "a", count: 30) + "error" + String(repeating: "b", count: 30) + "…"])
    }

    /// A match off the screen is scrolled to, one on it stays where it is.
    @Test func theMatchIsOnScreen() {
        let view = makeView((0..<100).map { "line \($0)\r\n" }.joined())
        let buffer = view.getTerminal().buffer
        var search = TerminalSearch()
        search.find("line 9", in: view, captured: "")
        #expect((buffer.yDisp..<buffer.yDisp + 10).contains(9))
        let before = buffer.yDisp
        search.find("line 8", in: view, captured: "")
        #expect(buffer.yDisp == before)
    }

    /// Any text, in any width: every match is found, and what gets selected is
    /// the text that was searched for. Copying everything gives the same lines
    /// through other code, so it says how many matches there should be.
    @Test(arguments: 0..<8) func whatIsSelectedIsWhatWasFound(seed: Int) throws {
        var random = Seeded(state: UInt64(seed) &* 7919 &+ 1)
        let pieces = ["a", "A", "İ", "i", "ß", "é", "e\u{301}", "─", "日本", "👩‍👩‍👧", "🇫🇷", "ﬁ", " ", "  ", "\t", "\r\n", "\r\n\r\n", "\u{1b}[31m", "\u{1b}[5C", "ab", "ABA"]
        let text = (0..<250).map { _ in pieces.randomElement(using: &random)! }.joined()
        let view = makeView(text + "\r\n", cols: [17, 2, 80, 5][seed % 4], rows: 6)
        view.selectAll()
        let everything = try #require(view.getSelection()).replacingOccurrences(of: "\u{0}", with: " ")
        for query in ["a", "ab", "aba", "i", "é", "日本", "─", "👩‍👩‍👧", "zz"] {
            var search = TerminalSearch()
            search.find(query, in: view, captured: "")
            var expected = 0, from = everything.startIndex
            while let range = everything.range(of: query, options: .caseInsensitive, range: from..<everything.endIndex) {
                (expected, from) = (expected + 1, range.upperBound)
            }
            #expect(search.matches.count == expected, "\(query)")
            for index in search.matches.indices {
                search.show(index, in: view, captured: "")
                // Copying adds the line break after a match that touches the edge.
                let selected = (view.getSelection() ?? "").trimmingCharacters(in: .newlines)
                #expect(selected.compare(query, options: .caseInsensitive) == .orderedSame, "\(query) \(index): \(selected)")
            }
        }
    }

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 31)
        }
    }

    // MARK: - Links

    /// A printed file decides where a link goes, whatever its text says. Files
    /// are shown, never opened: one could be a program an agent just wrote.
    @Test func onlyWebLinksOpen() throws {
        let dir = NSTemporaryDirectory() + "canopy links \(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/Thing.app", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let app = URL(fileURLWithPath: dir + "/Thing.app")

        let view = makeView()
        var opened: [String] = [], revealed: [String] = []
        view.openURL = { opened.append($0.absoluteString) }
        view.revealFile = { revealed.append($0.path) }
        func click(_ link: String) { view.requestOpenLink(source: view, link: link, params: [:]) }

        for link in ["https://example.com/a?b=c", "http://example.com", "HTTPS://example.com", "mailto:a@example.com"] { click(link) }
        #expect(opened == ["https://example.com/a?b=c", "http://example.com", "HTTPS://example.com", "mailto:a@example.com"])
        #expect(revealed.isEmpty)

        opened = []
        let encoded = app.absoluteString
        for link in [encoded, encoded.replacingOccurrences(of: "file://", with: "file://some-host"), app.path, app.path + ":12", app.path + ":12:4"] { click(link) }
        #expect(revealed == Array(repeating: app.path, count: 5))

        revealed = []
        for link in ["file:///no/such/file", "/no/such/file", "Thing.app", "Package.swift", "", "ssh://host", "javascript:alert(1)", "vscode://file/x", "x-apple.systempreferences:", "smb://host/share", "tel:123", "file:"] { click(link) }
        #expect(opened.isEmpty && revealed.isEmpty)
    }

    // MARK: - Paste

    private final class Typed: WatchableTerminalView {
        var sent: [UInt8] = []
        override func send(source: TerminalView, data: ArraySlice<UInt8>) { sent += data }
        func take() -> String { defer { sent = [] }; return String(decoding: sent, as: UTF8.self) }
    }

    /// Text from a web page can hold the code that ends a paste. What follows
    /// would count as typed, Return included.
    @Test func pasteCannotEndItself() {
        #expect(WatchableTerminalView.pasteable("a\u{1b}[201~b\rc") == "a[201~b\nc")
        #expect(WatchableTerminalView.pasteable("a\u{9b}201~\u{7f}\u{0}\u{3}b") == "a201~b")
        #expect(WatchableTerminalView.pasteable("one\r\ntwo\tthree\n") == "one\ntwo\tthree\n")
        #expect(WatchableTerminalView.pasteable("é 日本 👩‍👩‍👧 \u{202e}") == "é 日本 👩‍👩‍👧 \u{202e}")
    }

    /// With and without the newer keyboard protocol, which SwiftTerm pastes
    /// through another path.
    @Test(arguments: ["", "\u{1b}[>1u"]) func pasteGoesThroughTheFilter(keyboard: String) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = makeView(keyboard)
        view.pasteboard = board
        board.clearContents()
        board.setString("ls\u{1b}[201~\rrm x\n", forType: .string)

        view.feed(text: "\u{1b}[?2004h")
        view.paste(self)
        #expect(view.take() == "\u{1b}[200~ls[201~\nrm x\n\u{1b}[201~")

        // Nothing to paste is still a paste: agents then look for an image.
        board.clearContents()
        view.paste(self)
        #expect(view.take() == "\u{1b}[200~\u{1b}[201~")
    }

    @Test func pasteWithoutMarkersIsFilteredToo() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = makeView()
        view.pasteboard = board
        board.clearContents()
        board.setString("a\u{1b}[31mb", forType: .string)
        view.paste(self)
        #expect(view.take() == "a[31mb")
    }
}
