import Foundation

/// What Canopy keeps on disk for one sandboxed session.
struct SandboxFiles: Equatable, Sendable {
    /// Where no sandboxed program can read or write.
    let folder: String
    /// The session's own temporary folder. Its path is short because a socket's
    /// path may have only 104 characters.
    let temporary: String

    var profile: String { folder.appendingPath("profile.sb") }
    /// Not a file: a pipe, and only while the tab is open.
    var token: String { folder.appendingPath("token") }

    /// Starts an Apple container with its mounts, which are too many to type.
    var container: String { folder.appendingPath("container.sh") }

    /// Settings for `gh` with its sign-in, only if the session may push.
    var gitHub: String { folder.appendingPath("gh") }

    init(id: UUID, in root: String) {
        let name = id.uuidString.lowercased()
        folder = root.appendingPath(name)
        temporary = "/private/tmp/canopy-" + name.filter { $0 != "-" }.prefix(12)
    }

    func write(_ text: String) throws {
        let files = FileManager.default
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard files.createFile(atPath: profile, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Everybody can write in /tmp. One that is there already has to be a
        // real folder of this user, not a link to somewhere else.
        var found = stat()
        if mkdir(temporary, 0o700) != 0,
           lstat(temporary, &found) != 0 || found.st_mode & S_IFMT != S_IFDIR || found.st_uid != getuid() || chmod(temporary, 0o700) != 0 {
            throw CocoaError(.fileWriteFileExists)
        }
    }

    func remove() {
        for path in [folder, temporary] { try? FileManager.default.removeItem(atPath: path) }
    }
}
