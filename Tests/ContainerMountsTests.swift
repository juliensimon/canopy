import Foundation
import Testing
@testable import Canopy

/// What an Apple container can change on this Mac. The mounts are read from
/// what the `container` program is really given.
@Suite("Container mounts")
@MainActor
struct ContainerMountsTests {
    private let fm = FileManager.default

    private struct Mount { let source: String, target: String, isReadOnly: Bool }

    private func withState(_ body: (AppState, SandboxGround) async throws -> Void) async throws {
        let ground = try SandboxGround()
        let state = AppState(configDir: ground.home + "/.config/canopy")
        state.settings.sandboxBackend = .appleContainer
        state.agentEnvironment = AgentEnvironment(home: ground.home)
        defer { state.stopAllSessions() }
        try await body(state, ground)
    }

    /// A tab in the worktree `work`, or in the main folder of its repository.
    private func tab(_ state: AppState, _ ground: SandboxGround, inMain: Bool = false, worktree: String? = nil) -> SessionInfo {
        let project = Project(name: "p", repositoryPath: ground.home + "/repo"), worktree = worktree ?? ground.work
        state.projects = [project]
        return SessionInfo(
            name: "t", workingDirectory: inMain ? project.repositoryPath : worktree, projectId: project.id,
            worktreePath: inMain ? nil : worktree)
    }

    /// Runs the command as the tab's shell would, with a `container` that tells
    /// what it got.
    private func arguments(_ state: AppState, _ ground: SandboxGround, _ session: SessionInfo) throws -> [String] {
        #expect(state.prepareContainer(for: session) == nil)
        try ground.write("#!/bin/sh\nfor word; do printf '%s\\0' \"$word\"; done\n", to: "bin/container")
        chmod(ground.home + "/bin/container", 0o755)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", state.claudeCommand(for: session)]
        process.currentDirectoryURL = URL(fileURLWithPath: session.workingDirectory)
        process.environment = ["HOME": ground.home, "PATH": ground.home + "/bin:/usr/bin:/bin"]
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: output, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    private func mounts(_ state: AppState, _ ground: SandboxGround, _ session: SessionInfo) throws -> [Mount] {
        let words = try arguments(state, ground, session)
        return words.indices.filter { words[$0] == "--volume" }.map { index in
            let parts = words[index + 1].components(separatedBy: ":")
            #expect(parts.count == 2 || parts.dropFirst(2) == ["ro"])
            return Mount(source: parts[0], target: parts[1], isReadOnly: parts.count == 3)
        }
    }

    /// Whether a program in the container can change this path of the Mac. Of
    /// the mounts around a path, the innermost counts.
    private func opens(_ path: String, _ mounts: [Mount]) -> Bool {
        func rest(_ path: String, in folder: String) -> String? {
            path == folder ? "" : path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count)) : nil
        }
        return mounts.contains { mount in
            guard !mount.isReadOnly, let rest = rest(path, in: mount.source) else { return false }
            let inside = mount.target + rest
            let innermost = mounts.filter { inside == $0.target || inside.hasPrefix($0.target + "/") }.max { $0.target.count < $1.target.count }
            return innermost?.target == mount.target
        }
    }

    /// A Claude folder as people have it, also with links to where they really
    /// keep their settings.
    private func makeClaudeFolder(_ ground: SandboxGround) throws {
        try ground.write(#"{"statusLine":{"command":"~/.claude/line.sh"}}"#, to: "dotfiles/settings.json")
        try ground.write("echo a skill", to: "dotfiles/skills/a/SKILL.md")
        for name in ["todos/t", "hooks/h.sh", "plugins/p/x", "commands/c.md", "agents/a.md", "line.sh", "CLAUDE.md", "MORE.md", "history.jsonl"] {
            try ground.write("echo \(name)", to: ".claude/" + name)
        }
        try fm.createSymbolicLink(atPath: ground.home + "/.claude/settings.json", withDestinationPath: ground.home + "/dotfiles/settings.json")
        try fm.createSymbolicLink(atPath: ground.home + "/.claude/skills", withDestinationPath: ground.home + "/dotfiles/skills")
        try ground.write(#"{"mcpServers":{}}"#, to: ".claude.json")
    }

    // MARK: - What it can change

    @Test(arguments: [false, true]) func containerProtectsWhatRunsOnTheMac(inMain: Bool) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try makeClaudeFolder(ground)
            let mounts = try mounts(state, ground, tab(state, ground, inMain: inMain))

            for path in [
                // Programs of the person's, and what names them.
                ".claude/settings.json", "dotfiles/settings.json", ".claude/settings.local.json", ".claude/hooks/h.sh", ".claude/hooks/new",
                ".claude/plugins/p/x", ".claude/commands/new", ".claude/agents/new", ".claude/skills", "dotfiles/skills/a/SKILL.md",
                ".claude/line.sh", ".claude/CLAUDE.md", ".claude.json", ".gitconfig",
                // A name that nobody has thought of.
                ".claude/new-in-the-next-version",
                // What git runs, or where it says that is.
                "repo/.git/config", "repo/.git/hooks/post-commit", "repo/.git/worktrees/other/commondir",
            ] + (inMain ? ["repo/.git/worktrees/work/commondir"] : [
                "work/.git", "repo/.git/worktrees/work/commondir", "repo/.git/worktrees/work/gitdir",
                "repo/.git/commondir", "repo/.git/HEAD",
            ]) {
                #expect(!opens(ground.home + "/" + path, mounts), "\(path)")
            }
            for path in [
                ".claude/projects/x/y.jsonl", ".claude/sessions/1.json", ".claude/todos/x",
                "repo/file", "repo/.git/objects/aa/x", "repo/.git/refs/heads/x", "repo/.git/logs/HEAD",
            ] + (inMain ? ["repo/.git/index", "repo/.git/HEAD", "repo/.git/worktrees/new/HEAD"]
                : ["work/file", "repo/.git/worktrees/work/index", "repo/.git/worktrees/work/HEAD"]) {
                #expect(opens(ground.home + "/" + path, mounts), "\(path)")
            }
            // A folder that is no mount of its own could be moved away, and
            // another put in its place.
            let targets = Set(mounts.map(\.target))
            for folder in inMain ? ["repo/.git", "repo/.git/worktrees"] : ["repo/.git", "repo/.git/worktrees/work"] {
                #expect(targets.contains(ground.home + "/" + folder), "\(folder)")
            }
        }
    }

    /// Worktrees are often inside the repository's folder. Git on the Mac obeys
    /// the `.git` file in each, and each can be another tab's.
    @Test(arguments: [false, true]) func worktreesInsideStayTheirs(inMain: Bool) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            #expect(try await ground.run("cd ../repo && for n in near own; do git worktree add -q --detach trees/a/$n; done").worked)
            let trees = ground.home + "/repo/trees"
            let mounts = try mounts(state, ground, tab(state, ground, inMain: inMain, worktree: trees + "/a/own"))
            #expect(!opens(trees + "/a/near/.git", mounts))
            #expect(!opens(trees + "/a/own/.git", mounts))
            #expect(opens(trees + "/a/own/file", mounts) == !inMain)
            #expect(opens(ground.home + "/repo/file", mounts))
            #expect(opens(trees + "/a/new/file", mounts))
            let targets = mounts.map(\.target)
            #expect(Set(targets).isSuperset(of: [trees, trees + "/a", trees + "/a/near", trees + "/a/own"]))
            // A folder after the one it is in, or it would be covered.
            #expect(targets == targets.sorted())
            #expect(Set(targets).count == targets.count)
        }
    }

    /// Another tab's worktree, with this tab's in it. Holding the folders in
    /// between must not open them.
    @Test func aWorktreeAroundThisOneStaysClosed() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            #expect(try await ground.run("cd ../repo && git worktree add -q --detach t && git worktree add -q --detach t/a/own").worked)
            let trees = ground.home + "/repo/t"
            let mounts = try mounts(state, ground, tab(state, ground, worktree: trees + "/a/own"))
            #expect(opens(trees + "/a/own/file", mounts))
            for path in ["/.git", "/file", "/a/file", "/a/own/.git"] { #expect(!opens(trees + path, mounts), "\(path)") }
        }
    }

    /// In the main folder an agent can write such an entry itself. It must not
    /// have chosen what the next container may change.
    @Test(arguments: [false, true]) func aForgedWorktreeOpensNothing(pointsBack: Bool) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let git = ground.home + "/repo/.git"
            let inside = ["worktrees/other/logs/a", "modules/sub/refs/a", "hooks/a/b", "objects/aa"]
            for (number, place) in inside.enumerated() {
                let part = "repo/.git/worktrees/forged\(number)"
                try ground.write("\(git)/\(place)/.git\n", to: part + "/gitdir")
                try ground.write("../..\n", to: part + "/commondir")
                try fm.createDirectory(atPath: "\(git)/\(place)", withIntermediateDirectories: true)
                if pointsBack { try ground.write("gitdir: \(ground.home)/\(part)\n", to: "repo/.git/\(place)/.git") }
            }
            for inMain in [false, true] {
                let mounts = try mounts(state, ground, tab(state, ground, inMain: inMain))
                for path in ["worktrees/other/logs/x", "worktrees/other/logs/a/x", "hooks/a/x", "hooks/x"] {
                    #expect(!opens(git + "/" + path, mounts), "\(path), in the main folder: \(inMain)")
                }
                #expect(opens(git + "/objects/aa/x", mounts))
                #expect(!mounts.contains { $0.target.hasPrefix(git + "/modules") })
            }
        }
    }

    /// One that only says that it is a worktree.
    @Test func aFolderThatIsNoWorktreeIsLeftAlone() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try ground.write("\(ground.home)/repo/src/a/.git\n", to: "repo/.git/worktrees/forged/gitdir")
            try ground.write("code", to: "repo/src/a/file")
            let mounts = try mounts(state, ground, tab(state, ground, inMain: true))
            #expect(opens(ground.home + "/repo/src/a/file", mounts))
        }
    }

    /// A colon ends a path there, and the rest would be another place.
    @Test func aPathWithAColonIsRefused() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            #expect(try await ground.run("cd ../repo && git worktree add -q --detach 'a:b'").worked)
            let refusal = try #require(state.prepareContainer(for: tab(state, ground)))
            #expect(refusal.contains("repo/a:b"))
        }
    }

    /// A mount needs its source, and the same file under a mounted folder takes
    /// that folder's connection away. So those are copies.
    @Test func whatItReadsIsThePersonsOwn() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try makeClaudeFolder(ground)
            let mounts = try mounts(state, ground, tab(state, ground))
            func text(_ target: String) -> String? {
                mounts.first { $0.target == target }.flatMap { try? String(contentsOfFile: $0.source, encoding: .utf8) }
            }
            #expect(text("/root/.claude/settings.json") == ground.read("dotfiles/settings.json"))
            #expect(text("/root/.claude/line.sh") == "echo line.sh")
            #expect(text("/root/.claude/MORE.md") == "echo MORE.md")
            #expect(text("/root/.claude.json") == #"{"mcpServers":{}}"#)
            #expect(text("/root/.gitconfig") == ground.read(".gitconfig"))
            #expect(text(ground.work + "/.git") == ground.read("work/.git"))
            #expect(text(ground.home + "/repo/.git/config") == nil, "the whole folder is read-only")
            #expect(mounts.first { $0.target == "/root/.claude/skills" }?.source == ground.home + "/dotfiles/skills")
            #expect(!mounts.contains { $0.target.hasSuffix("history.jsonl") }, "not needed")
            for mount in mounts { #expect(fm.fileExists(atPath: mount.source), "\(mount.source)") }
        }
    }

    /// A Mac that never ran Claude or git, and a folder without a repository.
    @Test func nothingIsThereYet() async throws {
        try await withState { state, ground in
            let mounts = try mounts(state, ground, SessionInfo(name: "t", workingDirectory: ground.work))
            #expect(opens(ground.work + "/file", mounts))
            #expect(opens(ground.home + "/.claude/projects/x", mounts))
            #expect(try Set(fm.contentsOfDirectory(atPath: ground.home + "/.claude")) == ["projects", "sessions"])
            for mount in mounts { #expect(fm.fileExists(atPath: mount.source), "\(mount.source)") }
        }
    }

    /// Claude asks to sign in once, and not again in the next container.
    @Test func signInStaysInTheContainersFolder() async throws {
        try await withState { state, ground in
            try ground.write("from before", to: ".claude/.credentials.json")
            let session = SessionInfo(name: "t", workingDirectory: ground.work)
            let own = try #require(try mounts(state, ground, session).first { $0.target == "/root/.claude" }).source
            #expect(!own.hasPrefix(ground.home + "/.claude"))
            #expect(try String(contentsOfFile: own + "/.credentials.json", encoding: .utf8) == "from before")
            #expect(try fm.attributesOfItem(atPath: own)[.posixPermissions] as? Int == 0o700)

            try "signed in again".write(toFile: own + "/.credentials.json", atomically: true, encoding: .utf8)
            #expect(try mounts(state, ground, SessionInfo(name: "u", workingDirectory: ground.work)).contains { $0.source == own })
            #expect(try String(contentsOfFile: own + "/.credentials.json", encoding: .utf8) == "signed in again")
            #expect(ground.read(".claude/.credentials.json") == "from before")
        }
    }

    // MARK: - The command

    @Test func aFoldersNameIsNoCommand() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/it's $(touch ran) \"x\""
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            state.settings.containerFlags = "--memory 8g"
            let words = try arguments(state, ground, SessionInfo(name: "t", workingDirectory: folder))
            #expect(words.contains(folder + ":" + folder))
            #expect(words.firstIndex(of: "--workdir").map { words[$0 + 1] } == folder)
            #expect(Array(words.prefix(3)) == ["run", "-it", "--rm"])
            // The person's flags, the image, and then what runs in it.
            let image = try #require(words.firstIndex(of: "canopy-claude"))
            #expect(Array(words[(image - 2)..<image]) == ["--memory", "8g"])
            #expect(words[image + 1] == "sh")
            #expect(!fm.fileExists(atPath: folder + "/ran"))
        }
    }

    /// A terminal that is not ready yet keeps 1,024 bytes of a line.
    @Test func whatIsTypedIsShort() async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            try makeClaudeFolder(ground)
            let session = tab(state, ground)
            #expect(state.claudeCommand(for: session).utf8.count < 800)
            #expect(try arguments(state, ground, session).joined(separator: " ").utf8.count > 1024)
        }
    }

    // MARK: - When it does not start

    /// Nothing can be mounted over a link, and a link can be replaced.
    @Test(arguments: ["config", "hooks"]) func aLinkInTheRepositoryIsRefused(name: String) async throws {
        try await withState { state, ground in
            try await ground.makeRepository()
            let path = ground.home + "/repo/.git/" + name
            try? fm.removeItem(atPath: path)
            try ground.write("", to: "elsewhere/x")
            try fm.createSymbolicLink(atPath: path, withDestinationPath: ground.home + "/elsewhere" + (name == "config" ? "/x" : ""))
            let reason = try #require(state.prepareContainer(for: tab(state, ground, inMain: true)))
            #expect(reason.contains(path) && reason.contains("link"))
        }
    }

    @Test func theTabSaysWhyAndStartsNothing() async throws {
        try await withState { state, ground in
            try fm.createSymbolicLink(atPath: ground.work + "/.git", withDestinationPath: ground.home)
            let session = SessionInfo(name: "t", workingDirectory: ground.work)
            state.sessions = [session]
            state.startSession(session.id)
            let terminal = try #require(state.terminalSessions[session.id])
            let end = Date().addingTimeInterval(15)
            while terminal.launchRefusal == nil, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
            #expect(terminal.launchRefusal?.contains("link") == true)
            #expect(!terminal.isRunning)
        }
    }

    /// Stopping the last container takes seconds.
    @Test func aFolderThatBecameALinkIsNotMounted() async throws {
        try await withState { state, ground in
            let folder = ground.work + "/part", documents = ground.home + "/Documents"
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try ground.write("#!/bin/sh\necho started > ~/started\n", to: "bin/container")
            chmod(ground.home + "/bin/container", 0o755)
            let session = SessionInfo(name: "t", workingDirectory: folder)
            #expect(state.prepareContainer(for: session) == nil)
            let start = "PATH=\(ground.home)/bin:$PATH /bin/sh '\(state.sandboxFiles(of: session.id).container)' image"
            #expect(try await ground.run(start).worked)
            #expect(ground.read("started") == "started\n")
            try fm.removeItem(atPath: ground.home + "/started")
            try fm.removeItem(atPath: folder)
            try fm.createSymbolicLink(atPath: folder, withDestinationPath: documents)
            let result = try await ground.run(start)
            #expect(!result.worked && result.output.contains("leads somewhere else"), "\(result.output)")
            #expect(ground.read("started") == nil)
            #expect(state.prepareContainer(for: session)?.contains("Documents") == true)
            #expect(throws: ContainerMounts.Refusal.self) {
                try ContainerMounts(
                    folder: folder, repositories: [], environment: AgentEnvironment(home: ground.home),
                    own: ground.home + "/own", copies: ground.home + "/copies")
            }
        }
    }

    @Test func itsFilesGoWithTheTab() async throws {
        try await withState { state, ground in
            let session = SessionInfo(name: "t", workingDirectory: ground.work)
            state.sessions = [session]
            _ = try mounts(state, ground, session)
            let folder = state.sandboxFiles(of: session.id).folder
            #expect(fm.fileExists(atPath: folder))
            state.closeSession(id: session.id, force: true)
            #expect(!fm.fileExists(atPath: folder))
        }
    }
}
