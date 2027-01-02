import Foundation
import Testing
@testable import Canopy

/// A made-up home with a folder to work in, for trying the sandbox for real.
/// It is not in a temporary folder: a real profile allows those, and "outside"
/// has to be outside.
final class SandboxGround: @unchecked Sendable {
    static let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/sandbox-tests").path

    let root: String
    var home: String { root + "/h" }
    var work: String { home + "/work" }
    var temporary: String { home + "/tmp" }
    private var outsider: Process?
    private var terminal: [Int32] = []

    init() throws {
        let path = Self.base + "/" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        root = SandboxBackend.realResolvedPath(path)
        // This is inside Canopy's own repository. Nothing here may find it.
        try "not a repository\n".write(toFile: root + "/.git", atomically: true, encoding: .utf8)
        for folder in ["work", "tmp", "Documents"] {
            try FileManager.default.createDirectory(atPath: home + "/" + folder, withIntermediateDirectories: true)
        }
    }

    deinit {
        outsider?.terminate()
        for end in terminal { close(end) }
        Self.removeTemporaryFolders(config: home + "/.config/canopy")
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Each sandboxed session has a folder in /tmp that goes when its tab is
    /// closed. Tests end with their tabs open.
    static func removeTemporaryFolders(config: String) {
        let root = config + "/v2/sandbox"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            if let id = UUID(uuidString: name) { SandboxFiles(id: id, in: root).remove() }
        }
    }

    func write(_ text: String, to path: String) throws {
        let path = home + "/" + path
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func read(_ path: String) -> String? { try? String(contentsOfFile: home + "/" + path, encoding: .utf8) }

    /// Writes the profile down, as Canopy does.
    /// - Parameter line: left out, to see what it is good for.
    func save(_ profile: SandboxProfile, without line: Int? = nil) throws -> String {
        let path = root + "/\(UUID().uuidString).sb"
        var lines = profile.text.components(separatedBy: "\n")
        if let line {
            // The last filter of a rule also closes it. A rule without filters
            // would be about everything.
            let isLast = lines[line].hasPrefix("  ") && !lines[line + 1].hasPrefix("  ")
            if isLast, !lines[line - 1].hasPrefix("  ") { lines[line - 1] = "" } else if isLast { lines[line - 1] += ")" }
            lines[line] = ""
        }
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    /// `work` becomes a worktree of `repo`.
    func makeRepository() async throws {
        try write("[user]\nname = a\nemail = a@b.c\n[init]\ndefaultBranch = main\n", to: ".gitconfig")
        let made = try await run("""
            cd .. && git init -q repo && cd repo && git commit -q --allow-empty -m x && git worktree add -q ../work \
            && git worktree add -q --detach ../other \
            && git init -q s && cd s && git commit -q --allow-empty -m x && cd .. && mkdir .git/modules && mv s/.git .git/modules/sub \
            && mkdir ../work/sub && echo 'gitdir: ../../repo/.git/modules/sub' > ../work/sub/.git
            """)
        try #require(made.worked, "\(made.output)")
    }

    /// Something outside: a program with a socket and a service, and another
    /// tab's terminal, in which someone has typed.
    func startOutsider() async throws -> [String: String] {
        let probe = try await Self.probe.value
        let process = Process()
        process.executableURL = URL(fileURLWithPath: probe)
        let service = "org.canopy.test.\(UUID().uuidString)"
        process.arguments = ["serve", "s", service]
        process.currentDirectoryURL = URL(fileURLWithPath: home + "/Documents")
        process.environment = ["PLANTED": "yes"]
        let ready = Pipe()
        process.standardOutput = ready
        try process.run()
        outsider = process
        _ = await Task.detached { ready.fileHandleForReading.availableData }.value
        // Both ends, or there is nobody to write to.
        var master: Int32 = -1, slave: Int32 = -1, name = [CChar](repeating: 0, count: 128)
        try #require(openpty(&master, &slave, &name, nil, nil) == 0)
        terminal = [master, slave]
        try #require(Darwin.write(master, "typed\n", 6) == 6)
        let other = name.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return ["OUTSIDER": "\(process.processIdentifier)", "OTHER": other, "SERVICE": service]
    }

    struct Result: Sendable {
        let status: Int32
        let output: String
        var worked: Bool { status == 0 }
    }

    /// macOS cannot open very many terminals at the same moment.
    private actor Turns {
        private var free = 12
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func take() async {
            if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
        }
        func give() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
    }
    private static let turns = Turns()

    /// Runs a command in `work`, in a terminal of its own, as an agent would.
    /// It waits without holding a thread. It throws if the command never
    /// started: that would look like a sandbox that holds.
    func run(_ command: String, in profile: String? = nil, variables: [String: String] = [:], again: Bool = true) async throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        let inner = profile.map {
            "exec /usr/bin/sandbox-exec -D TTY=\"$(tty)\" -f '\($0)' /bin/sh -c \"$CMD\""
        } ?? "exec /bin/sh -c \"$CMD\""
        let started = "started-\(UUID().uuidString)"
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-c", inner]
        process.currentDirectoryURL = URL(fileURLWithPath: work)
        process.environment = [
            "HOME": home, "TMPDIR": temporary, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm", "LANG": "C",
            "CMD": "echo \(started)\n" + command, "ID": UUID().uuidString, "PROBE": try await Self.probe.value,
        ].merging(variables) { $1 }
        process.standardInput = FileHandle.nullDevice
        let file = root + "/out-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: file, contents: nil)
        let out = try #require(FileHandle(forWritingAtPath: file))
        process.standardOutput = out
        process.standardError = out
        await Self.turns.take()
        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { done in
                process.terminationHandler = { done.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { done.resume(throwing: error) }
                // Its programs get the hangup from their terminal.
                DispatchQueue.global().asyncAfter(deadline: .now() + 40) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            }
        } catch {
            await Self.turns.give()
            throw error
        }
        await Self.turns.give()
        try? out.close()
        let output = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        // The Mac can be out of terminals for a moment. Then nothing ran.
        if !output.contains(started), output.contains("openpty:"), again {
            try await Task.sleep(for: .seconds(1))
            return try await run(command, in: profile, variables: variables, again: false)
        }
        try #require(output.contains(started), "never started: \(output)")
        return Result(status: status, output: output.replacingOccurrences(of: started, with: ""))
    }

    /// What a shell cannot do by itself. Exit 0: it worked.
    static let probe = Task { () throws -> String in
        let folder = base + "/probe-\(ProcessInfo.processInfo.processIdentifier)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try source.write(toFile: folder + "/probe.c", atomically: true, encoding: .utf8)
        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clang.arguments = ["-w", folder + "/probe.c", "-o", folder + "/probe"]
        let status: Int32 = try await withCheckedThrowingContinuation { done in
            clang.terminationHandler = { done.resume(returning: $0.terminationStatus) }
            do { try clang.run() } catch { done.resume(throwing: error) }
        }
        try #require(status == 0)
        atexit { try? FileManager.default.removeItem(
            atPath: SandboxGround.base + "/probe-\(ProcessInfo.processInfo.processIdentifier)") }
        return folder + "/probe"
    }

    private static let source = #"""
    #include <arpa/inet.h>
    #include <errno.h>
    #include <fcntl.h>
    #include <mach-o/dyld.h>
    #include <mach/mach.h>
    #include <servers/bootstrap.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/ioctl.h>
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <termios.h>
    #include <unistd.h>

    static int un(const char *path, int serve) {
        struct sockaddr_un a = {.sun_family = AF_UNIX};
        strlcpy(a.sun_path, path, sizeof a.sun_path);
        int s = socket(AF_UNIX, SOCK_STREAM, 0);
        int r = serve ? bind(s, (void *)&a, sizeof a) || listen(s, 9) : connect(s, (void *)&a, sizeof a);
        if (r) perror(path);
        return r ? -1 : s;
    }
    // Nothing answers there. Only whether the attempt is allowed counts.
    static int tried(int type) {
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(443)};
        inet_pton(AF_INET, "192.0.2.1", &a.sin_addr);
        int s = socket(AF_INET, type, 0);
        fcntl(s, F_SETFL, O_NONBLOCK);
        int r = type == SOCK_DGRAM ? sendto(s, "x", 1, 0, (void *)&a, sizeof a) : connect(s, (void *)&a, sizeof a);
        if (r < 0) perror("192.0.2.1");
        return r < 0 && errno == EPERM;
    }
    static int local(void) {
        struct sockaddr_in a = {.sin_family = AF_INET};
        socklen_t n = sizeof a;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        int s = socket(AF_INET, SOCK_STREAM, 0), c = socket(AF_INET, SOCK_STREAM, 0);
        if (bind(s, (void *)&a, n) || listen(s, 1) || getsockname(s, (void *)&a, &n)) { perror("serve"); return 1; }
        if (connect(c, (void *)&a, n)) { perror("connect"); return 1; }
        return accept(s, 0, 0) < 0;
    }
    int main(int argc, char **argv) {
        const char *what = argc > 1 ? argv[1] : "";
        if (!strcmp(what, "serve")) { 
            mach_port_t port;
            if (un(argv[2], 1) < 0 || bootstrap_check_in(bootstrap_port, argv[3], &port)) return 1;
            puts("ready"); fflush(stdout); for (;;) pause(); }
        if (!strcmp(what, "connect")) return un(argv[2], 0) < 0;
        if (!strcmp(what, "service")) {
            mach_port_t port;
            kern_return_t r = bootstrap_look_up(bootstrap_port, argv[2], &port);
            if (r) printf("%s: %s\n", argv[2], bootstrap_strerror(r));
            return r != 0;
        }
        if (!strcmp(what, "own")) return un(argv[2], 1) < 0 || un(argv[2], 0) < 0;
        if (!strcmp(what, "type")) { if (ioctl(0, TIOCSTI, "x")) { perror("TIOCSTI"); return 1; } return 0; }
        if (!strcmp(what, "tcp")) return tried(SOCK_STREAM);
        if (!strcmp(what, "udp")) return tried(SOCK_DGRAM);
        if (!strcmp(what, "local")) return local();
        // Opened as an app: leave a mark beside it.
        char path[4096]; unsigned size = sizeof path;
        if (_NSGetExecutablePath(path, &size)) return 1;
        char *end = strstr(path, "/Mark.app/");
        if (!end) return 2;
        strcpy(end, "/opened");
        return fclose(fopen(path, "w"));
    }
    """#
}
