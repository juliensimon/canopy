import Testing
import Foundation
@testable import Canopy

/// Found by the monkey (window, seed 33). `runProcess` blocks a Swift
/// concurrency thread until a block on a global queue has read stderr. With
/// every such thread blocked, the system starts no thread for those blocks:
/// nothing asynchronous in the app runs again.
///
/// On the main actor, and waiting with a timer, because when it fails there is
/// no other thread left. The process cannot recover then: run it on its own.
@Suite("Git calls at the same time")
@MainActor
struct GitDeadlockTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func manyGitCallsAtOnceAllReturn() async throws {
        let folder = NSTemporaryDirectory() + "canopy-git-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let calls = ProcessInfo.processInfo.activeProcessorCount * 6, done = Counter()
        for _ in 0..<calls {
            Task.detached(priority: .userInitiated) {
                _ = await GitService().diffStat(repoPath: folder)
                done.add()
            }
        }
        let end = Date().addingTimeInterval(20)
        while done.value < calls, Date() < end {
            await withCheckedContinuation { wait in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait.resume() }
            }
        }
        #expect(done.value == calls)
        if done.value < calls { print("GIT DEADLOCK \(done.value) of \(calls)"); fflush(stdout) }
    }
}
