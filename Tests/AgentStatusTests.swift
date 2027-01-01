import Testing
import Foundation
@testable import Canopy

/// Parsing what agents report through the terminal (OSC 7501).
///
/// The text comes from whatever is running in the PTY, so every test that
/// feeds it something odd is a security test as much as a parsing one.
@Suite("Agent status")
struct AgentStatusTests {

    private func parse(_ payload: String) -> AgentStatusReport? {
        AgentStatusReport.parse(Array(payload.utf8)[...])
    }

    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    private func status(
        _ state: AgentState, _ reason: AgentBlockReason? = nil,
        _ message: String? = nil, app: String? = nil
    ) -> AgentStatus {
        AgentStatus(state: state, reason: reason, message: message, app: app)
    }

    // MARK: - Parsing

    /// Captured from Claude Code 2.1.358.
    @Test func parsesWhatClaudeSends() {
        #expect(parse("?") == .query)
        #expect(parse("state=clear") == .clear(id: ""))
        #expect(parse("state=working:app=claude-code")
            == .update(id: "", status(.working, app: "claude-code")))
        #expect(parse("state=blocked:app=claude-code:kind=permission:msg=\(b64("approve Bash: ls"))")
            == .update(id: "", status(.blocked, .permission, "approve Bash: ls", app: "claude-code")))
    }

    /// The protocol is at revision 0.2. A newer agent must not go dark because
    /// it added a field.
    @Test func unknownKeysAndKindsAreTolerated() {
        #expect(parse("state=idle:future=1") == .update(id: "", status(.idle)))
        #expect(parse("state=idle:msg=%%%") == .update(id: "", status(.idle)))
        #expect(parse("state=blocked:kind=telepathy") == .update(id: "", status(.blocked)))
    }

    @Test(arguments: ["", "state=", "state=dancing", "app=x", "state=idle:id=", "state=idle:id=a b"])
    func malformedReportsAreIgnored(_ payload: String) {
        #expect(parse(payload) == nil)
    }

    @Test func oversizedReportsAreIgnored() {
        #expect(parse("state=idle:x=" + String(repeating: "a", count: 4087)) == nil)
    }

    /// The state is what turns the tab amber. Losing it because the command
    /// waiting for approval is long, or was cut in the middle of a character,
    /// would hide the one thing worth showing.
    @Test func aBadMessageNeverCostsTheState() {
        #expect(parse("state=blocked:msg=A") == .update(id: "", status(.blocked)))
        #expect(parse("state=blocked:msg=" + b64(String(repeating: "a", count: 2100)))
            == .update(id: "", status(.blocked)))
        let cut = Data(Array("run \u{e9}".utf8).dropLast()).base64EncodedString()
        #expect(parse("state=blocked:msg=\(cut)") == .update(id: "", status(.blocked, nil, "run \u{FFFD}")))
    }

    /// A reason only means something while blocked.
    @Test func reasonIsDroppedUnlessBlocked() {
        #expect(parse("state=working:kind=permission") == .update(id: "", status(.working)))
    }

    // MARK: - Display text

    /// Escape codes would restyle a tooltip, and a direction override can make
    /// "approve rm -rf" read as something else.
    @Test func messageIsMadeSafe() {
        let raw = "run\u{1b}[31m\n\u{202E}evil\u{200B} " + String(repeating: "x", count: 400)
        guard case .update(_, let parsed)? = parse("state=error:msg=\(b64(raw))"),
              let message = parsed.message else {
            Issue.record("no message")
            return
        }
        #expect(message.hasPrefix("run [31m evil x"))
        #expect(message.count == 200)
    }

    /// One letter can carry hundreds of accents and still count as a single
    /// character, which would paint over everything around it.
    @Test func stackedAccentsAreCapped() {
        let shown = AgentStatusReport.displayText("e" + String(repeating: "\u{301}", count: 900))
        #expect(shown?.unicodeScalars.count == 200)
    }

    @Test func blankMessageIsNoMessage() {
        #expect(parse("state=error:msg=\(b64(" \n\u{200B} "))") == .update(id: "", status(.error)))
    }

    @Test func summaryNamesTheReason() {
        #expect(status(.idle).summary == "Idle")
        #expect(status(.working, nil, "ignored").summary == "Working")
        #expect(status(.done).summary == "Just Finished")
        #expect(status(.blocked, .permission, "approve Bash: ls").summary == "Needs permission: approve Bash: ls")
        #expect(status(.blocked, .question).summary == "Has a question")
        #expect(status(.blocked, .auth).summary == "Needs you to sign in")
        #expect(status(.blocked).summary == "Waiting for your input")
        #expect(status(.error, nil, "API Error: 400").summary == "Error: API Error: 400")
        #expect(status(.error).summary == "Error")
    }

    // MARK: - Records

    /// Codex reports a pending approval under its own id while its root stays
    /// put, so reading only the root would miss the one state that needs you.
    @Test func aBlockedRecordWinsThenRootThenNewest() throws {
        var records = AgentStatusRecords()
        #expect(records.effective == nil)
        records.apply(try #require(parse("state=working:id=a")))
        #expect(records.effective?.state == .working)
        records.apply(try #require(parse("state=idle")))
        #expect(records.effective?.state == .idle)
        records.apply(try #require(parse("state=blocked:id=a/b")))
        #expect(records.effective?.state == .blocked)
        records.apply(try #require(parse("state=clear:id=a")))      // clears a and a/b
        #expect(records.effective?.state == .idle)
        records.apply(try #require(parse("state=clear")))
        #expect(records.effective == nil)
    }

    @Test func clearingAnIdLeavesItsNamesakesAlone() throws {
        var records = AgentStatusRecords()
        records.apply(try #require(parse("state=blocked:id=ab")))
        records.apply(try #require(parse("state=clear:id=a")))
        #expect(records.effective?.state == .blocked)
    }

    /// A program printing endless ids must not grow memory without limit.
    @Test func recordsAreBounded() throws {
        var records = AgentStatusRecords()
        for i in 0..<100 { records.apply(try #require(parse("state=blocked:id=r\(i)"))) }
        for i in 36..<100 { records.apply(try #require(parse("state=clear:id=r\(i)"))) }
        #expect(records.effective == nil)   // r0…r35 were dropped, oldest first
    }
}
