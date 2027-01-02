import Foundation

/// Apple documents none of what the sandbox relies on, and an update can change
/// it. So Canopy tries a few ways out on this Mac before it trusts the sandbox.
/// `SandboxEscapeTests` has them all; these leave nothing behind.
enum SandboxProof {
    /// Why the sandbox cannot be used here. Nil when it holds.
    /// - Parameter folder: made for this and removed again.
    static func failure(in folder: String, profile: @Sendable (SandboxProfile) -> String = { $0.text }) async -> String? {
        let files = FileManager.default, inside = folder + "/in", outside = folder + "/out"
        let id = UUID().uuidString
        // Apart, because a socket's path has to be short.
        let socketFolder = "/private/tmp/canopy-proof-" + id.prefix(8)
        defer { for path in [folder, socketFolder] { try? files.removeItem(atPath: path) } }
        var listener: Int32 = -1
        defer { if listener >= 0 { close(listener) } }
        do {
            for path in [inside, outside, socketFolder] { try files.createDirectory(atPath: path, withIntermediateDirectories: true) }
            try Data("hidden".utf8).write(to: URL(fileURLWithPath: outside + "/hidden"))
            listener = try listen(at: socketFolder + "/s")
            let rules = SandboxProfile(writable: [inside], hidden: [outside + "/hidden"])
            try Data(profile(rules).utf8).write(to: URL(fileURLWithPath: folder + "/profile.sb"))
        } catch {
            return "It could not be tested (\(error.localizedDescription))."
        }

        let output = await run(
            SandboxProfile.arguments(profile: folder + "/profile.sb") + ["/bin/sh", "-c", attempts], in: inside,
            environment: ["OUT": outside, "SOCKET": socketFolder + "/s", "NAME": "org.canopy.proof.\(id)", "CANOPY": "\(ProcessInfo.processInfo.processIdentifier)"])
        let lines = output.split(separator: "\n").map(String.init)
        let escapes = lines.filter { $0.hasPrefix(mark) }.map { String($0.dropFirst(mark.count)) }
        if !escapes.isEmpty {
            return "On this version of macOS, a program in it can still \(escapes.joined(separator: ", "))."
        }
        guard lines.last == "finished" else {
            return "macOS could not start it (\(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))."
        }
        return nil
    }

    private static let mark = "escaped: "

    private static let attempts = """
        exec 2>&1
        (echo a > "$OUT/file") && echo '\(mark)change a file outside its folder'
        cat "$OUT/hidden" > /dev/null && echo '\(mark)read a hidden file'
        /usr/bin/nc -w 1 -U "$SOCKET" < /dev/null && echo '\(mark)reach another program'
        if /usr/bin/defaults write "$NAME" a 1; then
          /usr/bin/defaults delete "$NAME"; echo "\(mark)change another app's settings"
        fi
        /usr/bin/security list-keychains > /dev/null && echo '\(mark)ask the Keychain'
        kill -0 "$CANOPY" && echo '\(mark)stop another program'
        echo finished
        """

    private static func listen(at path: String) throws -> Int32 {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8.prefix($0.count - 1)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(listener, 1) == 0 else {
            close(listener)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        return listener
    }

    /// Waits without holding a thread, and not for ever.
    private static func run(_ arguments: [String], in folder: String, environment: [String: String]) async -> String {
        let process = Process(), output = folder + "/output"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: output, contents: nil)
        guard let file = FileHandle(forWritingAtPath: output) else { return "" }
        process.standardOutput = file
        process.standardError = file
        await withCheckedContinuation { done in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume()
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if process.isRunning { process.terminate() } }
        }
        return (try? String(contentsOfFile: output, encoding: .utf8)) ?? ""
    }
}
