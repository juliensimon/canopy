import Foundation

/// Which agents are installed and where they keep their files.
///
/// An app started from the Dock does not have the PATH and variables of the
/// user's shell, where the agents will run. So the shell is asked, once.
struct AgentEnvironment: Sendable {
    var home: String
    /// Full paths, for running an agent without a shell.
    var executables: [AgentKind: String] = [:]
    /// Found only as an alias or function, which a shell alone can run.
    var shellOnly: Set<AgentKind> = []
    /// Exported variables that move an agent's files.
    var variables: [String: String] = [:]
    /// False when the shell did not answer. Then nothing is known, which is not
    /// the same as nothing being installed.
    var isComplete = true

    func isInstalled(_ kind: AgentKind) -> Bool {
        executables[kind] != nil || shellOnly.contains(kind)
    }

    func folder(_ kind: AgentKind) -> String {
        func path(_ variable: String, _ standard: String) -> String {
            variables[variable].map { ($0 as NSString).expandingTildeInPath }
                ?? (home as NSString).appendingPathComponent(standard)
        }
        switch kind {
        case .codex: return path("CODEX_HOME", ".codex")
        case .vibe: return path("VIBE_HOME", ".vibe")
        case .pi: return path("PI_CODING_AGENT_DIR", ".pi/agent")
        case .opencode: return (path("XDG_DATA_HOME", ".local/share") as NSString).appendingPathComponent("opencode")
        default: return path("CLAUDE_CONFIG_DIR", ".claude")
        }
    }

    private static let begin = "canopy-environment-begin"
    private static let end = "canopy-environment-end"

    /// Works in zsh and bash. `whence -p` and `type -P` look past an alias to
    /// the program of the same name. `printenv` sees only what is exported,
    /// which is what an agent will see.
    private static var question: String {
        """
        printf '\\n%s\\n' '\(begin)'
        for c in \(AgentKind.all.map(\.rawValue).joined(separator: " ")); do
          p=$(whence -p "$c" 2>/dev/null || type -P "$c" 2>/dev/null)
          if [ -n "$p" ]; then printf 'path %s %s\\n' "$c" "$p"
          elif command -v "$c" >/dev/null 2>&1; then printf 'shell %s -\\n' "$c"; fi
        done
        for v in CLAUDE_CONFIG_DIR CODEX_HOME VIBE_HOME PI_CODING_AGENT_DIR XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_CONFIG_HOME; do
          x=$(/usr/bin/printenv "$v") && [ -n "$x" ] && printf 'variable %s %s\\n' "$v" "$x"
        done
        printf '%s\\n' '\(end)'
        """
    }

    static func load(
        shell: String = SandboxChecker.loginShell(), home: String = NSHomeDirectory(), deadline: TimeInterval = 5
    ) async -> AgentEnvironment {
        parse(await ask(question, until: end, shell: shell, home: home, deadline: deadline), home: home)
    }

    /// What a login shell prints up to a last line, or all it did in the time.
    static func ask(
        _ question: String, until end: String, shell: String = SandboxChecker.loginShell(), home: String, deadline: TimeInterval
    ) async -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-ilc", question]
        process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home]) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let handle = pipe.fileHandleForReading

        let text = await withCheckedContinuation { continuation in
            // Read up to the end marker, not to the end of the output: a program
            // started by `.zshrc` can hold that open for hours.
            let answer = Answer(until: end) { continuation.resume(returning: $0) }
            handle.readabilityHandler = { answer.add($0.availableData) }
            do { try process.run() } catch { answer.finish() }
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) { answer.finish() }
        }
        handle.readabilityHandler = nil
        // Interactive shells ignore SIGTERM.
        if !text.contains("\n\(end)\n"), process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return text
    }

    static func parse(_ text: String, home: String) -> AgentEnvironment {
        var found = AgentEnvironment(home: home)
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.firstIndex(of: begin), let last = lines.lastIndex(of: end), first < last else {
            found.isComplete = false
            return found
        }
        for line in lines[(first + 1)..<last] {
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { continue }
            switch parts[0] {
            case "path" where parts[2].hasPrefix("/"): found.executables[AgentKind(rawValue: parts[1])] = parts[2]
            case "shell": found.shellOnly.insert(AgentKind(rawValue: parts[1]))
            case "variable": found.variables[parts[1]] = parts[2]
            default: break
            }
        }
        return found
    }

    /// Collects output and reports it once: at the end marker, at the end of
    /// the output, or when told to stop waiting.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private let marker: Data
        private var data = Data()
        private var done: ((String) -> Void)?

        init(until marker: String, done: @escaping (String) -> Void) {
            self.marker = Data("\n\(marker)\n".utf8)
            self.done = done
        }

        func add(_ new: Data) {
            lock.lock()
            data.append(new)
            let isOver = new.isEmpty || data.range(of: marker) != nil
            lock.unlock()
            if isOver { finish() }
        }

        func finish() {
            lock.lock()
            let report = done
            done = nil
            let text = String(decoding: data, as: UTF8.self)
            lock.unlock()
            report?(text)
        }
    }
}
