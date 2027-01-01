import Testing
import Foundation
@testable import Canopy

/// How Canopy starts and ends a Docker sandbox. Measured on sbx 0.57: a
/// sandbox outlives the `sbx run` that made it, with Claude still working in it
/// and its permission prompts off. Starting it again with the folders or the
/// `--memory` it was made with is refused.
@Suite("Docker sandbox sessions")
@MainActor
struct DockerSandboxSessionTests {
    private func makeState(folders: [String] = ["/Users/x/wt/login"]) -> (AppState, [SessionInfo], String) {
        let dir = NSTemporaryDirectory() + "canopy-sbx-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let state = AppState(configDir: dir)
        state.settings.sandboxBackend = .dockerSbx
        let project = Project(name: "p", repositoryPath: "/Users/x/dev/repo")
        state.projects = [project]
        state.sessions = folders.map {
            SessionInfo(name: "s", workingDirectory: $0, projectId: project.id, worktreePath: $0)
        }
        return (state, state.sessions, dir)
    }

    /// Runs the command with a stand-in `sbx` and returns the calls it got.
    private func calls(_ command: String, existing: [String], in dir: String) throws -> [String] {
        let log = dir + "/calls", bin = dir + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        if [ "$1" = ls ]; then printf '%s\\n' \(existing.map { "'\($0)'" }.joined(separator: " ")); exit 0; fi
        printf '%s' "$1" >> '\(log)'; shift
        for a in "$@"; do printf '|%s' "$a" >> '\(log)'; done; echo >> '\(log)'
        """
        try script.write(toFile: bin + "/sbx", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/sbx")
        try? FileManager.default.removeItem(atPath: log)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-fc", command]
        shell.environment = ["PATH": bin + ":/usr/bin:/bin"]
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        return ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    @Test func theFirstLaunchMakesTheSandboxThenAttaches() throws {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.sbxFlags = "--memory 8g"
        state.settings.claudeFlags = "--model opus"
        let name = try #require(state.vm(for: sessions[0])?.name)
        let got = try calls(state.claudeCommand(for: sessions[0]), existing: ["claude-login"], in: dir)
        #expect(got == [
            "create|--name|\(name)|--memory|8g|claude|.|/Users/x/dev/repo",
            "run|--name|\(name)|claude|--|--model|opus",
        ])
    }

    /// The bug: a worktree session started once, and never again.
    @Test func theNextLaunchOnlyAttaches() throws {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.sbxFlags = "--memory 8g"
        state.settings.claudeFlags = ""
        let name = try #require(state.vm(for: sessions[0])?.name)
        let got = try calls(state.claudeCommand(for: sessions[0]), existing: ["claude-login", name], in: dir)
        #expect(got == ["run|--name|\(name)|claude|--"])
    }

    /// Without a path, `sbx create` makes a sandbox with no folder in it.
    @Test func aPlainFolderIsNamedToo() throws {
        let (state, _, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.claudeFlags = ""
        let plain = SessionInfo(name: "s", workingDirectory: "/Users/x/notes")
        state.sessions = [plain]
        let name = try #require(state.vm(for: plain)?.name)
        let got = try calls(state.claudeCommand(for: plain), existing: [], in: dir)
        #expect(got.first == "create|--name|\(name)|claude|.")
    }

    /// `--rm` is for `sbx run` alone, and one that was stopped is still there.
    @Test func aThrowawaySandboxIsMadeAfreshEachTime() throws {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.sbxFlags = "--rm"
        state.settings.claudeFlags = ""
        let name = try #require(state.vm(for: sessions[0])?.name)
        let got = try calls(state.claudeCommand(for: sessions[0]), existing: [name], in: dir)
        #expect(got == [
            "rm|--force|\(name)",
            "run|--name|\(name)|--rm|claude|.|/Users/x/dev/repo|--",
        ])
    }

    /// sbx names a sandbox after the folder's last part, so the second of two
    /// projects with a worktree called `login` could not start.
    @Test func foldersWithTheSameNameGetTheirOwn() throws {
        let (state, sessions, dir) = makeState(folders: ["/Users/x/a/login", "/Users/x/b/login"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let names = sessions.compactMap { state.vm(for: $0)?.name }
        #expect(Set(names).count == 2)
        #expect(names.allSatisfy { $0.hasPrefix("canopy-login-") })
    }

    /// The name has to be the same after a restart, or the sandbox is lost.
    @Test func theNameDependsOnTheFolderAlone() {
        let (first, a, dir1) = makeState()
        let (second, b, dir2) = makeState()
        defer { for dir in [dir1, dir2] { try? FileManager.default.removeItem(atPath: dir) } }
        #expect(first.vm(for: a[0]) != nil)
        #expect(first.vm(for: a[0]) == second.vm(for: b[0]))
    }

    /// Stopping one tab's sandbox must not end the agent in the other tab.
    @Test func twoTabsOnOneFolderDoNotShare() throws {
        let (state, sessions, dir) = makeState(folders: ["/Users/x/wt/login", "/Users/x/wt/login"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let first = try #require(state.vm(for: sessions[0]))
        state.terminalSession(for: sessions[0]).vm = first
        let second = try #require(state.vm(for: sessions[1]))
        #expect(second.name == first.name + "-2")
        #expect(state.vm(for: sessions[0]) == first)
    }

    /// 2 to 63 letters, digits, hyphens or periods, per `sbx run --help`.
    @Test(arguments: ["/Users/x/wt/féature łogin (2)", "/Users/x/wt/日本", "/", "/Users/x/" + String(repeating: "long-", count: 40)])
    func anyFolderGivesAValidName(_ folder: String) throws {
        let (state, sessions, dir) = makeState(folders: [folder])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let name = try #require(state.vm(for: sessions[0])?.name)
        #expect(name.range(of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", options: .regularExpression) != nil)
        #expect(name.count <= 60)
    }

    @Test func aNameInTheUsersFlagsIsLeftAlone() throws {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        state.settings.sbxFlags = "--name mine"
        #expect(state.vm(for: sessions[0]) == nil)
        #expect(state.claudeCommand(for: sessions[0]).hasPrefix("sbx run --name mine claude . '/Users/x/dev/repo' --"))
    }

    @Test func closingTheTabStopsTheSandbox() throws {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let terminal = state.terminalSession(for: sessions[0])
        let vm = try #require(state.vm(for: sessions[0]))
        var stopped: [SessionVM] = []
        terminal.stopVM = { stopped.append($0) }
        terminal.vm = vm
        state.performCloseSession(id: sessions[0].id)
        #expect(stopped == [vm])
        #expect(vm.stopCommand == "sbx stop \(vm.name)")
    }

    /// Claude asks whether to trust an added folder, with "No" chosen, each
    /// time it starts in a sandbox. There it runs without permission checks, so
    /// adding the folder changes nothing else.
    @Test func theMainRepositoryIsMountedButNotAdded() {
        let (state, sessions, dir) = makeState()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(!state.effectiveClaudeFlags(for: sessions[0]).contains("--add-dir"))
        #expect(state.claudeCommand(for: sessions[0]).contains("'/Users/x/dev/repo'"))
        state.settings.sandboxBackend = .claudeNative
        #expect(state.effectiveClaudeFlags(for: sessions[0]).contains("--add-dir"))
    }
}
