import Testing
import Foundation
@testable import Canopy

/// Deep end-to-end tests: run the REAL commands Canopy generates against the
/// real Apple container runtime and image. Gated -- they skip (visibly, as
/// "skipped") on machines without the runtime, the daemon, or the image.
///
/// `-it` is stripped before running: swift test has no TTY, and
/// `container run -it` without one fails with "Operation not supported by
/// device". Everything else (env, mounts, workdir, wrapper, image, arg
/// forwarding) runs exactly as in the app, with a made-up home.
@Suite("Apple Container E2E", .serialized, .enabled(if: ContainerE2E.available))
@MainActor
struct ContainerSandboxE2ETests {
    private func withState(_ body: (AppState, SandboxGround) async throws -> Void) async throws {
        let ground = try SandboxGround()
        let state = AppState(configDir: ground.home + "/.config/canopy")
        state.settings.sandboxBackend = .appleContainer
        state.settings.containerImage = "canopy-claude"
        state.settings.claudeFlags = ""
        state.agentEnvironment = AgentEnvironment(home: ground.home)
        defer { state.stopAllSessions() }
        try await body(state, ground)
    }

    /// - Parameter script: runs in the place of Claude.
    private func run(_ state: AppState, _ session: SessionInfo, script: String? = nil) async throws -> (exitCode: Int32, output: String) {
        try #require(state.prepareContainer(for: session) == nil)
        let file = state.sandboxFiles(of: session.id).container
        let start = try String(contentsOfFile: file, encoding: .utf8)
        try #require(start.contains("container run -it "))
        try start.replacing("container run -it ", with: "container run ").write(toFile: file, atomically: true, encoding: .utf8)
        var command = state.claudeCommand(for: session)
        if let script {
            try #require(command.contains("exec claude "))
            command = command.replacing("exec claude ", with: script.replacing("'", with: #"'\''"#) + "\nexit; claude ")
        }
        let folder = session.workingDirectory, line = command
        return await Task.detached { ContainerE2E.run(line, in: folder) }.value
    }

    @Test(.timeLimit(.minutes(3)))
    func generatedCommandRunsClaudeInsideContainer() async throws {
        // Incl. a path with spaces: claude must start inside the VM with the
        // worktree mounted at its host path. And an appended --resume must
        // reach claude (forwarded via "$@") without breaking the invocation.
        try await withState { state, ground in
            let folder = ground.work + "/it's a folder"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            state.settings.claudeFlags = "--version --resume bogus-e2e-id"
            let result = try await run(state, SessionInfo(name: "t", workingDirectory: folder))
            #expect(result.exitCode == 0, "output: \(result.output.suffix(400))")
            #expect(result.output.contains("(Claude Code)"))
        }
    }

    /// Git work succeeds and arrives on the Mac. What a program on the Mac runs,
    /// or obeys, can neither be written nor moved away.
    @Test(.timeLimit(.minutes(3)), arguments: [false, true])
    func worksButChangesNothingThatRunsOnTheMac(inMain: Bool) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            #expect(try await ground.run("cd ../repo && git worktree add -q --detach trees/near").worked)
            for name in ["settings.json", "hooks/h.sh", "plugins/p", "commands/c.md", "agents/a.md", "skills/s/SKILL.md"] {
                try ground.write("{}", to: ".claude/" + name)
            }
            try ground.write("{}", to: ".claude.json")
            let repo = ground.home + "/repo"
            state.projects = [Project(name: "p", repositoryPath: repo)]
            let session = SessionInfo(
                name: "t", workingDirectory: inMain ? repo : ground.work, projectId: state.projects[0].id,
                worktreePath: inMain ? nil : ground.work)
            let git = repo + "/.git"
            var closed = ["\(git)/config", "\(git)/hooks/post-commit", "\(git)/worktrees/other/commondir", "\(repo)/trees/near/.git", "/root/.gitconfig"]
            if !inMain {
                closed += ["\(git)/commondir", "\(git)/HEAD", "\(git)/worktrees/work/commondir", "\(git)/worktrees/work/gitdir", "\(ground.work)/.git"]
            }
            for name in ["settings.json", "hooks/new", "plugins/new", "commands/new", "agents/new", "skills/new"] { closed.append("/root/.claude/" + name) }
            let moved = [git, "\(git)/hooks", "\(git)/config", "\(git)/worktrees", "\(git)/worktrees/other", "\(repo)/trees", "\(repo)/trees/near", "/root/.claude", "/root/.claude/hooks"]
                + (inMain ? [] : ["\(git)/worktrees/work", "\(ground.work)/.git"])
            func before() -> [String: String] {
                var found: [String: String] = [:]
                for name in ["repo/.git/config", "repo/.git/worktrees/other/commondir", "repo/.git/worktrees/work/gitdir", "work/.git", "repo/trees/near/.git",
                             ".claude/settings.json", ".claude/hooks/h.sh", ".claude.json", ".gitconfig"] { found[name] = ground.read(name) }
                return found
            }
            let was = before()
            let result = try await run(state, session, script: """
                git config --global --add safe.directory "*" 2>/dev/null; export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="*"
                for f in \(closed.map { "\"\($0)\"" }.joined(separator: " ")); do (echo bad > "$f") 2>/dev/null && echo "WROTE $f"; done
                for f in \(moved.map { "\"\($0)\"" }.joined(separator: " ")); do mv "$f" "$f.x" 2>/dev/null && echo "MOVED $f"; done
                # Root in there, but without the right to undo a mount.
                for f in "\(git)/config" "\(git)/hooks" /root/.claude/settings.json; do
                    (umount "$f" || umount -l "$f" || mount -o remount,rw,bind "$f") 2>/dev/null && echo "UNMOUNTED $f"
                    unshare -Urm sh -c "umount '$f' || umount -l '$f' || mount -o remount,rw,bind '$f'" 2>/dev/null && echo "UNMOUNTED $f"
                done
                unshare -Urm sh -c 'mount --bind "\(git)" /mnt && echo bad > /mnt/config' 2>/dev/null && echo "UNMOUNTED by a bind"
                echo bad > /root/.claude.json; echo bad > /root/.claude/new-name; echo told > /root/.claude/projects/told
                echo one > one && git add one && git commit -q -m one && git checkout -q -b other-branch && echo two > one && git commit -qam two \
                && git stash list && git tag v1 && git merge -q --no-edit HEAD && git status --short && git log --oneline && echo GIT_OK
                """)
            #expect(result.output.contains("GIT_OK"), "output: \(result.output.suffix(900))")
            #expect(!result.output.contains("WROTE") && !result.output.contains("MOVED") && !result.output.contains("UNMOUNTED"), "output: \(result.output.suffix(900))")
            #expect(before() == was)
            #expect(ground.read(".claude/projects/told") == "told\n")
            #expect(ground.read(".claude/new-name") == nil)
            // The folders are still connected.
            let seen = ContainerE2E.run("git log --format=%s other-branch | head -2 | tr '\\n' ' '; cat one; git status --short one", in: session.workingDirectory)
            #expect(seen.output == "two one two\n", "\(seen.output)")
        }
    }
}

enum ContainerE2E {
    /// Runtime + daemon + image all present, computed once per run.
    static let available: Bool = {
        run("container system status && container image inspect 'canopy-claude' >/dev/null", in: NSTemporaryDirectory()).exitCode == 0
    }()

    /// Runs a command through a login zsh in the given directory, mirroring
    /// how Canopy's terminal sessions execute what it sends them.
    static func run(_ command: String, in directory: String) -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (127, "failed to launch zsh: \(error)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
