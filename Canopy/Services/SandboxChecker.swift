import Foundation

/// Checks whether the CLI tools required by a sandbox backend are available.
///
/// Uses a login shell to resolve PATH so that tools installed via Homebrew
/// or Docker Desktop are found even when running from a GUI app.
struct SandboxChecker {
    enum Status: Equatable {
        case available
        case missingDocker
        case missingSbx
        case missingContainer
        case containerSystemStopped
        case missingKernel
    }

    /// Checks that the given backend's tools are installed and ready.
    static func check(backend: SandboxBackend) async -> Status {
        switch backend {
        case .off, .canopy:
            return .available
        case .claudeNative:
            // Seatbelt is part of macOS -- "there is nothing to install".
            // No prerequisite chain, so Save must never disable itself and
            // verifySandbox must never reset the picker back to .off.
            return .available
        case .dockerSbx:
            return await check()
        case .appleContainer:
            guard await commandExists("container") else { return .missingContainer }
            // The runtime daemon must be started once per boot
            // (`container system start`) before containers can run.
            guard await succeeds("container system status") else { return .containerSystemStopped }
            // `system status` exits 0 even when no default Linux kernel is
            // installed, but `container run` then fails. The kernel symlink
            // lives in the runtime's app root.
            guard await succeeds(#"test -e "$HOME/Library/Application Support/com.apple.container/kernels/default.kernel-arm64""#) else { return .missingKernel }
            return .available
        }
    }

    /// Checks for both `docker` and `sbx` in PATH.
    static func check() async -> Status {
        guard await commandExists("docker") else { return .missingDocker }
        guard await commandExists("sbx") else { return .missingSbx }
        return .available
    }

    /// Returns a shell path that supports `-ilc` for login/interactive command execution.
    ///
    /// Falls back to `/bin/zsh` when the user's configured shell is incompatible
    /// (for example, `fish`) so command checks don't fail incorrectly.
    static func loginShell() -> String {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let name = URL(fileURLWithPath: shell).lastPathComponent
        switch name {
        case "zsh", "bash":
            return shell
        default:
            return "/bin/zsh"
        }
    }

    /// Returns true if the given command name is found in the user's shell PATH.
    ///
    /// Uses `-ilc` (interactive login) so that both `.zprofile` and `.zshrc` are
    /// sourced -- Homebrew's PATH is often configured in `.zshrc` only.
    static func commandExists(_ name: String) async -> Bool {
        await succeeds("which \(name)")
    }

    /// Stops a session's VM and returns at once, because an app that is
    /// quitting cannot wait.
    static func stop(_ vm: SessionVM) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: loginShell())
        process.arguments = ["-ilc", vm.stopCommand]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            NSLog("Canopy: could not stop %@ (%@)", vm.name, "\(error)")
        }
    }

    /// What a command in a login shell exits with, or nil if it did not within
    /// the time. Waits without holding a thread.
    static func exitCode(of command: String, in folder: String, home: String, deadline: TimeInterval = 15) async -> Int32? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: loginShell())
        process.arguments = ["-ilc", command]
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { done in
            process.terminationHandler = { done.resume(returning: $0.terminationReason == .exit ? $0.terminationStatus : nil) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                return done.resume(returning: nil)
            }
            // Interactive shells ignore SIGTERM.
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    /// Returns true if the given shell command exits 0 in a login shell.
    static func succeeds(_ command: String) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: loginShell())
        process.arguments = ["-ilc", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            // Spawn failure is not the same as "tool missing", but callers
            // can only see false -- at least leave a trace for diagnosis.
            NSLog("Canopy: SandboxChecker could not run %@ (%@)", command, "\(error)")
            return false
        }
    }
}
