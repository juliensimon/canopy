import Testing
import Foundation
import AppKit
import UserNotifications
@testable import Canopy

@Suite("NotificationService")
struct NotificationServiceTests {

    @Test func contentCarriesTitleSubtitleAndBody() {
        let id = UUID()
        let content = NotificationService.makeContent(
            title: "MyProject",
            subtitle: "feature-branch",
            sessionId: id
        )

        #expect(content.title == "MyProject")
        #expect(content.subtitle == "feature-branch")
        #expect(content.body == "Session finished")
    }

    @Test func contentEncodesSessionIdForRoutingAndCoalescing() {
        let id = UUID()
        let content = NotificationService.makeContent(
            title: "P",
            subtitle: "S",
            sessionId: id
        )

        #expect(content.threadIdentifier == id.uuidString)
        #expect(content.userInfo["sessionId"] as? String == id.uuidString)
    }

    @Test func contentRequestsDefaultSound() {
        let content = NotificationService.makeContent(
            title: "P",
            subtitle: "S",
            sessionId: UUID()
        )
        #expect(content.sound != nil)
    }

    @Test func selectSessionNotificationNameIsStable() {
        // Stability matters: AppState observes this name. Renaming the constant
        // without updating the observer would silently break click-to-focus.
        #expect(Notification.Name.canopySelectSession.rawValue == "canopySelectSession")
    }

    // MARK: - routeResponseUserInfo

    @Test func routeResponsePostsSelectSessionForValidId() async {
        let id = UUID()
        let received = await withCheckedContinuation { (cont: CheckedContinuation<UUID?, Never>) in
            let observer = NotificationCenter.default.addObserver(
                forName: .canopySelectSession,
                object: nil,
                queue: .main
            ) { note in
                cont.resume(returning: note.userInfo?["sessionId"] as? UUID)
            }
            NotificationService.routeResponseUserInfo(["sessionId": id.uuidString])
            // Observer removal happens after resume; schedule via main after a tick.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        #expect(received == id)
    }

    @Test func routeResponseIgnoresMissingSessionId() {
        var fired = false
        let observer = NotificationCenter.default.addObserver(
            forName: .canopySelectSession,
            object: nil,
            queue: .main
        ) { _ in fired = true }
        defer { NotificationCenter.default.removeObserver(observer) }

        NotificationService.routeResponseUserInfo([:])
        NotificationService.routeResponseUserInfo(["other": "value"])
        #expect(fired == false)
    }

    @Test func routeResponseIgnoresMalformedSessionId() {
        var fired = false
        let observer = NotificationCenter.default.addObserver(
            forName: .canopySelectSession,
            object: nil,
            queue: .main
        ) { _ in fired = true }
        defer { NotificationCenter.default.removeObserver(observer) }

        NotificationService.routeResponseUserInfo(["sessionId": "not-a-uuid"])
        #expect(fired == false)
    }

    // Note: we can't instantiate NotificationService.shared under `swift test` —
    // UNUserNotificationCenter.current() requires a bundled app and crashes
    // otherwise. The post methods are therefore only exercised via the real app.

    /// Routing must be identical whatever the text, so clicking any
    /// notification selects its session.
    @Test func customBodyKeepsTheRouting() {
        let id = UUID()
        let content = NotificationService.makeContent(
            title: "p", subtitle: "s", sessionId: id, body: "Needs permission: approve Bash: ls"
        )
        #expect(content.body == "Needs permission: approve Bash: ls")
        #expect(content.threadIdentifier == id.uuidString)
        #expect(content.userInfo["sessionId"] as? String == id.uuidString)
    }

    // MARK: - When to notify

    @Test @MainActor func notifiesOnTheTransitionsThatMatter() {
        #expect(AppState.notification(from: .working, to: .justFinished) == .finished)
        #expect(AppState.notification(from: .working, to: .needsInput) == .needsInput)
        #expect(AppState.notification(from: .working, to: .failed) == .failed)
        #expect(AppState.notification(from: .justFinished, to: .idle) == nil)
        #expect(AppState.notification(from: .needsInput, to: .working) == nil)
        #expect(AppState.notification(from: .needsInput, to: .idle) == nil)
    }

    /// From the agent's report to the words on screen. "Session finished" for
    /// a permission prompt is actively misleading: nothing finished, the agent
    /// is stalled and stays stalled.
    @Test(arguments: [
        (true, true, ["Needs permission: approve Bash: ls", "Error", "Session finished"]),
        (false, true, ["Needs permission: approve Bash: ls"]),
        (true, false, ["Error", "Session finished"]),
    ])
    @MainActor func reportsBecomeNotifications(
        onFinish: Bool, onNeedsInput: Bool, expected: [String]
    ) async throws {
        _ = NSApplication.shared    // AppState reads NSApp.isActive; false here
        let state = AppState(configDir: NSTemporaryDirectory() + "canopy-test-\(UUID().uuidString)")
        state.settings.notifyOnFinish = onFinish
        state.settings.notifyOnNeedsInput = onNeedsInput
        var bodies: [String] = []
        state.postSessionNotification = { _, subtitle, _, body in
            #expect(subtitle == "feature")
            bodies.append(body)
        }
        let session = SessionInfo(name: "feature", workingDirectory: "/tmp/wt-notify")
        state.sessions.append(session)
        let terminal = state.terminalSession(for: session)

        let message = Data("approve Bash: ls".utf8).base64EncodedString()
        let steps = [
            ("state=working", ""), ("state=blocked:kind=permission:msg=\(message)", "Needs permission: approve Bash: ls"),
            ("state=working", ""), ("state=error", "Error"),
            ("state=working", ""), ("state=done", "Session finished"), ("state=idle", ""),
        ]
        for (payload, body) in steps {
            _ = terminal.handleStatusPayload(Array(payload.utf8)[...])
            try await Task.sleep(for: .milliseconds(400))
            // On a busy machine, the next report could overtake this one's
            // notification and cancel it.
            let deadline = Date().addingTimeInterval(10)
            while expected.contains(body), bodies.last != body, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        #expect(bodies == expected)
    }

    /// Printing a hostile file can flip a tab thousands of times a second, and
    /// an approval an agent's own rules answer at once never needed you.
    @Test @MainActor func aStateThatDoesNotLastNotifiesNobody() async throws {
        _ = NSApplication.shared
        let state = AppState(configDir: NSTemporaryDirectory() + "canopy-test-\(UUID().uuidString)")
        var bodies: [String] = []
        state.postSessionNotification = { _, _, _, body in bodies.append(body) }
        let session = SessionInfo(name: "feature", workingDirectory: "/tmp/wt-flood")
        state.sessions.append(session)
        let terminal = state.terminalSession(for: session)

        for _ in 0..<1000 {
            _ = terminal.handleStatusPayload(Array("state=blocked".utf8)[...])
            _ = terminal.handleStatusPayload(Array("state=working".utf8)[...])
        }
        try await Task.sleep(for: .milliseconds(600))
        #expect(bodies.isEmpty)

        _ = terminal.handleStatusPayload(Array("state=blocked".utf8)[...])
        for _ in 0..<750 where bodies.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(400))
        #expect(bodies == ["Waiting for your input"])
    }

    /// A newer notification replaces the last one for the same session, so an
    /// answered prompt does not stay behind in Notification Center.
    @Test func oneNotificationPerSession() {
        let id = UUID()
        let content = NotificationService.makeContent(title: "p", subtitle: "s", sessionId: id)
        #expect(NotificationService.makeRequest(content, sessionId: id).identifier
            == NotificationService.makeRequest(content, sessionId: id).identifier)
        #expect(NotificationService.makeRequest(content, sessionId: id).identifier
            != NotificationService.makeRequest(content, sessionId: UUID()).identifier)
    }
}
