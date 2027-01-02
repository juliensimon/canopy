import Foundation

/// Gives a secret to whoever opens a file, one after the other, without the secret
/// being in a file, in a command, or in a variable that every other program of
/// this person can read.
///
/// The tab's shell opens it, outside the sandbox, and hands it on already open.
/// Inside, its folder is hidden, so nothing there can open it again.
final class SecretPipe: @unchecked Sendable {
    private let path: String
    private let secret: Data
    private let lock = NSLock()
    private var isClosed = false
    private var _hasEnded = false
    private var wake: Int32 = -1

    /// Nothing waits for a reader any more.
    var hasEnded: Bool { lock.withLock { _hasEnded } }

    init(path: String, secret: String) throws {
        self.path = path
        self.secret = Data(secret.utf8)
        guard place() else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        Thread.detachNewThread { [self] in serve() }
    }

    /// Until `close`. It waits in the kernel, so it costs a thread and no time.
    private func serve() {
        while !lock.withLock({ isClosed }) {
            let end = open(path, O_WRONLY | O_CLOEXEC)
            guard end >= 0 else {
                if errno == EINTR { continue }
                break
            }
            // A new one for the next reader: this reader still has the old one
            // open, and would get the secret a second time.
            let (isWanted, goesOn) = lock.withLock { (!isClosed, !isClosed && place()) }
            if isWanted {
                // A reader that has left already would end Canopy otherwise.
                _ = fcntl(end, F_SETNOSIGPIPE, 1)
                _ = secret.withUnsafeBytes { write(end, $0.baseAddress, $0.count) }
            }
            Darwin.close(end)
            if !goesOn { break }
        }
        lock.withLock {
            _hasEnded = true
            if wake >= 0 { Darwin.close(wake) }
            wake = -1
        }
    }

    private func place() -> Bool {
        let new = path + ".new"
        unlink(new)
        return mkfifo(new, 0o600) == 0 && rename(new, path) == 0
    }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            // Ends the waiting: it is for a reader.
            if !_hasEnded { wake = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
            unlink(path)
        }
    }
}
