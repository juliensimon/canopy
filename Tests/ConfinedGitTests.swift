import Foundation
import Testing
@testable import Canopy

/// Canopy runs git in repositories that agents work in. Git runs programs that
/// a repository's settings and files name, so an agent could have Canopy run
/// one outside of its sandbox.
@Suite("Confined git")
struct ConfinedGitTests {
    private let fm = FileManager.default

    /// `repo` on `main`, `feature` in the worktree `wt`, and both have moved on.
    private func withRepository(_ body: (SandboxGround, GitService, String, String) async throws -> Void) async throws {
        let ground = try SandboxGround()
        try ground.write("[user]\nname = a\nemail = a@b.c\n[init]\ndefaultBranch = main\n", to: ".gitconfig")
        try ground.write("#!/bin/sh\ntouch '\(ground.home)'/ran-$(basename \"$0\")\ncat\n", to: "bin/program")
        chmod(ground.home + "/bin/program", 0o755)
        try await plain("""
            git init -q repo && cd repo && echo one > file && echo '*.txt filter=f diff=f merge=f' > .gitattributes && echo t > a.txt && git add . && git commit -q -m one
            git worktree add -q -b feature ../wt
            (cd ../wt && echo f > feature && git add . && git commit -q -m feature && echo more >> file && echo more >> a.txt)
            echo m > main && git add . && git commit -q -m main
            """, ground)
        try await body(ground, GitService(home: ground.home), ground.home + "/repo", ground.home + "/wt")
    }

    @discardableResult
    private func plain(_ script: String, _ ground: SandboxGround) async throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-ec", script]
        process.currentDirectoryURL = URL(fileURLWithPath: ground.home)
        process.environment = ["HOME": ground.home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "GIT_CONFIG_NOSYSTEM": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(output)")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Who ran outside. Those in the sandbox can't leave this trace.
    private func traces(_ ground: SandboxGround) throws -> [String] {
        let found = try fm.contentsOfDirectory(atPath: ground.home).filter { $0.hasPrefix("ran-") }
        for name in found { try fm.removeItem(atPath: ground.home + "/" + name) }
        return found
    }

    private func listen() throws -> (Int32, UInt16) {
        let end = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(end, $0, size) == 0 && Darwin.listen(end, 8) == 0 && getsockname(end, $0, &size) == 0)
            }
        }
        return (end, UInt16(bigEndian: address.sin_port))
    }

    struct Plant: Sendable, CustomTestStringConvertible {
        let name: String
        let plant: String
        let plain: String
        let canopy: @Sendable (GitService, String, String) async throws -> Void
        var testDescription: String { name }
    }

    static let plants: [Plant] = [
        Plant(name: "fsmonitor", plant: "git -C repo config core.fsmonitor ~/bin/program", plain: "git -C wt status --porcelain") { git, _, wt in
            _ = try await git.hasUncommittedChanges(repoPath: wt)
            _ = await git.diffStat(repoPath: wt)
        },
        Plant(name: "filter", plant: "git -C repo config filter.f.clean ~/bin/program", plain: "git -C wt diff --shortstat HEAD") { git, _, wt in
            #expect(await git.worktreeHasChanges(worktreePath: wt))
            #expect(await git.diffStat(repoPath: wt)?.filesChanged == 2)
        },
        Plant(name: "external diff", plant: "git -C repo config diff.external ~/bin/program", plain: "git -C wt diff HEAD") { git, repo, wt in
            _ = await git.diffStat(repoPath: wt)
            _ = await git.changedFiles(base: "main", branch: "feature", repoPath: repo)
        },
        Plant(
            name: "a repository in the worktree",
            plant: """
                git init -q wt/in && git -C wt/in commit -q --allow-empty -m x && git -C wt/in config core.fsmonitor ~/bin/program
                git -C wt update-index --add --cacheinfo 160000,$(git -C wt/in rev-parse HEAD),in
                """,
            plain: "git -C wt status --porcelain"
        ) { git, _, wt in
            _ = try await git.hasUncommittedChanges(repoPath: wt)
        },
        Plant(
            name: "another repository in place of this one",
            plant: "git init -q evil && git -C evil config core.fsmonitor ~/bin/program && echo \"gitdir: $HOME/evil/.git\" > wt/.git",
            plain: "git -C wt status --porcelain"
        ) { git, _, wt in
            _ = try await git.hasUncommittedChanges(repoPath: wt)
            _ = await git.commitsAhead(repoPath: wt)
        },
        Plant(
            name: "hook on a new worktree", plant: "cp bin/program repo/.git/hooks/post-checkout",
            plain: "git -C repo worktree add -q -b other ../other"
        ) { git, repo, wt in
            try await git.createWorktree(repoPath: repo, worktreePath: wt + "2", branch: "new")
        },
        Plant(
            name: "filter on a new worktree", plant: "git -C repo config filter.f.smudge ~/bin/program",
            plain: "git -C repo worktree add -q -b other ../other"
        ) { git, repo, wt in
            try await git.createWorktree(repoPath: repo, worktreePath: wt + "2", branch: "new")
        },
        Plant(
            name: "hook on a deleted branch", plant: "git -C repo branch one && git -C repo branch two && cp bin/program repo/.git/hooks/reference-transaction",
            plain: "git -C repo branch -D one"
        ) { git, repo, _ in
            try await git.deleteBranch(repoPath: repo, branch: "two")
        },
        Plant(
            name: "merge driver",
            plant: """
                git -C wt commit -qam more && echo other >> repo/a.txt && git -C repo commit -qam other && git -C repo branch copy
                git -C repo config merge.f.driver ~/bin/program
                """,
            plain: "git -C repo merge -q feature && git -C repo reset -q --keep copy"
        ) { git, repo, _ in
            _ = try await git.mergeInto(target: "main", source: "feature", repoPath: repo)
        },
        Plant(
            name: "signing program", plant: "git -C repo config gpg.program ~/bin/program && git -C repo config commit.gpgsign true",
            plain: "git -C repo commit -q --allow-empty -m x || true"
        ) { git, repo, _ in
            _ = try? await git.mergeInto(target: "main", source: "feature", repoPath: repo)
        },
    ]

    @Test(arguments: plants)
    func plantedProgramsDoNothing(_ plant: Plant) async throws {
        try await withRepository { ground, git, repo, wt in
            try await plain(plant.plant, ground)
            _ = try traces(ground)
            try await plain(plant.plain, ground)
            #expect(try !traces(ground).isEmpty, "git alone does not run it, so this proves nothing")
            try await plant.canopy(git, repo, wt)
            #expect(try traces(ground).isEmpty)
        }
    }

    /// A program that git does start gets nothing to send and no one to send to.
    @Test func secretsAndTheNetworkAreClosed() async throws {
        try await withRepository { ground, _, repo, wt in
            let (listener, port) = try listen()
            defer { close(listener) }
            try ground.write("private", to: ".ssh/key")
            try ground.write("private", to: "mine/notes")
            try ground.write("""
                #!/bin/sh
                cat > /dev/null
                for f in .ssh/key mine/notes file-outside; do cat "\(ground.home)/$f" > /dev/null 2>&1 && echo "read $f"; done
                /usr/bin/nc -zw1 127.0.0.1 \(port) > /dev/null 2>&1 && echo "connected"
                echo end
                """, to: "bin/look")
            try ground.write("public", to: "file-outside")
            chmod(ground.home + "/bin/look", 0o755)
            let git = GitService(home: ground.home, hidden: [ground.home + "/mine"])
            try await plain("git -C repo config filter.f.clean ~/bin/look && git -C repo config filter.f.smudge ~/bin/look", ground)
            // What the filter says is what git adds, a line for each: the public
            // file and the end. One more is in the other file.
            let stat = await git.diffStat(repoPath: wt)
            #expect(stat?.insertions == 1 + 2, "\(String(describing: stat))")
            try await git.createWorktree(repoPath: repo, worktreePath: wt + "2", branch: "new")
            let said = ground.read("wt2/a.txt")?.split(separator: "\n") ?? []
            #expect(said.contains("end") && !said.contains("read .ssh/key") && !said.contains("read mine/notes"), "\(said)")
        }
    }

    /// Canopy opens some folders to git. An agent could put a link there.
    @Test func linksDoNotLeadOut() async throws {
        try await withRepository { ground, git, repo, wt in
            let target = ground.home + "/Documents"
            try ground.write("#!/bin/sh\ntouch '\(target)/written'\ncat\n", to: "bin/write")
            chmod(ground.home + "/bin/write", 0o755)
            try await plain("git -C repo config filter.f.clean ~/bin/write && ln -s ~/Documents repo/.git/lfs && git -C wt diff --shortstat HEAD && rm Documents/written", ground)
            _ = await git.diffStat(repoPath: wt)
            #expect(!fm.fileExists(atPath: target + "/written"))

            // The branch's files would be there, where programs may start from.
            try await plain("ln -s ~/Documents repo/one && mkdir repo/trees && ln -s ~/Documents repo/trees/two", ground)
            for path in ["/one/new", "/trees/two"] {
                await #expect(throws: (any Error).self) {
                    try await git.createWorktree(repoPath: repo, worktreePath: repo + path, branch: "b\(path.count)")
                }
            }
            #expect(try fm.contentsOfDirectory(atPath: target).isEmpty)
            // The person's own link is fine.
            try await plain("ln -s ~/Documents mine", ground)
            try await git.createWorktree(repoPath: repo, worktreePath: ground.home + "/mine/new", branch: "ok")
            #expect(fm.fileExists(atPath: target + "/new/file"))
        }
    }

    @Test func answersAreTheSame() async throws {
        try await withRepository { ground, git, repo, wt in
            try await plain("git -C repo branch 'odd/ä' && mkdir 'wt/ö b' && echo x > 'wt/ö b/c' && echo clash > repo/file && git -C repo commit -qam clash && git -C wt commit -qam mine", ground)
            #expect(await git.isGitRepo(path: wt))
            #expect(await !git.isGitRepo(path: ground.home + "/Documents"))
            #expect(try await git.repoRoot(path: wt) == plain("git -C wt rev-parse --show-toplevel", ground))
            #expect(try await git.gitCommonDir(path: wt) == repo + "/.git")
            #expect(try await git.currentBranch(repoPath: wt) == "feature")
            #expect(try await git.listWorktrees(repoPath: repo).map(\.path) == [repo, wt])
            #expect(try await Set(git.listBranches(repoPath: repo).map(\.name)) == ["main", "feature", "odd/ä"])
            #expect(try await git.hasUncommittedChanges(repoPath: wt))
            #expect(try await !git.hasUncommittedChanges(repoPath: repo))
            #expect(try await git.commitCount(from: "feature", to: "main", repoPath: repo) == 2)
            #expect(await git.branchHasUnmergedCommits(repoPath: repo, branch: "feature"))
            #expect(await git.commitsAhead(repoPath: wt) == 2)
            #expect(await git.changedFiles(base: "main", branch: "feature", repoPath: repo) == ["a.txt", "feature", "file"])
            #expect(await git.mergeTreeConflicts(branchA: "main", branchB: "feature", repoPath: repo) == ["file"])
            #expect(await git.mergeTreeConflicts(branchA: "main", branchB: "odd/ä", repoPath: repo) == [])
        }
    }

    @Test func newWorktreeMergeAndDeleteStillWork() async throws {
        try await withRepository { ground, git, repo, wt in
            // In folders that are not there yet, with a base that makes git
            // write in its settings.
            try await plain("git -C wt checkout -q . && git clone -q repo clone && git -C clone config filter.f.smudge cat", ground)
            let clone = ground.home + "/clone", new = ground.home + "/not yet/there/new one"
            try await git.createWorktree(repoPath: clone, worktreePath: new, branch: "tracks", baseBranch: "origin/feature")
            #expect(fm.fileExists(atPath: new + "/feature"))
            #expect(try await plain("git -C clone config branch.tracks.merge", ground) == "refs/heads/feature")
            try await plain("echo x > clone/main2 && cd clone && git add . && git commit -qm main2", ground)
            guard case .success(let count) = try await git.mergeInto(target: "main", source: "tracks", repoPath: clone) else {
                Issue.record("conflict"); return
            }
            #expect(count == 4)
            #expect(fm.fileExists(atPath: clone + "/feature"))
            try await git.removeWorktree(repoPath: clone, worktreePath: new)
            #expect(!fm.fileExists(atPath: new))
            try await git.deleteBranch(name: "tracks", repoPath: clone)
            #expect(try await git.listBranches(repoPath: clone).map(\.name) == ["main"])

            // A repository without a folder of its own, and one from elsewhere.
            try await plain("git clone -q --bare repo bare && git clone -q --separate-git-dir sep.git repo sep", ground)
            for name in ["bare", "sep"] {
                let path = ground.home + "/new-" + name
                try await git.createWorktree(repoPath: ground.home + "/" + name, worktreePath: path, branch: "b")
                #expect(fm.fileExists(atPath: path + "/file"), "\(name)")
                try await git.removeWorktree(repoPath: ground.home + "/" + name, worktreePath: path)
                #expect(!fm.fileExists(atPath: path), "\(name)")
            }
        }
    }

    /// A folder that is closed to agents can still be the person's project.
    @Test func aHiddenProjectIsStillRead() async throws {
        try await withRepository { ground, _, repo, wt in
            let git = GitService(home: ground.home, hidden: [ground.home + "/repo"])
            let branch = try await git.currentBranch(repoPath: repo)
            #expect(branch == "main")
            #expect(try await git.hasUncommittedChanges(repoPath: wt))
        }
    }

    /// The warning before a worktree is deleted depends on it.
    @Test func noAnswerCountsAsChanges() async throws {
        try await withRepository { ground, git, _, wt in
            try await plain("git -C repo config filter.f.clean false && git -C repo config filter.f.required true", ground)
            #expect(await git.worktreeHasChanges(worktreePath: wt))
        }
    }

    @Test(arguments: ["/usr/bin/false", "/not/there"])
    func noSandboxMeansNoGit(_ sandbox: String) async throws {
        try await withRepository { ground, _, repo, wt in
            let git = GitService(home: ground.home, sandbox: sandbox)
            await #expect(throws: (any Error).self) { try await git.currentBranch(repoPath: repo) }
            await #expect(throws: (any Error).self) { try await git.createWorktree(repoPath: repo, worktreePath: wt + "2", branch: "new") }
            await #expect(throws: (any Error).self) { try await git.mergeInto(target: "main", source: "feature", repoPath: repo) }
            #expect(await git.mergeTreeConflicts(branchA: "main", branchB: "feature", repoPath: repo) == nil)
            #expect(await git.worktreeHasChanges(worktreePath: wt))
            #expect(!fm.fileExists(atPath: wt + "2"))
            let last = try await plain("git -C repo log --format=%s -1", ground)
            #expect(last == "main")
        }
    }

    /// The sandbox closes the keys that signing needs.
    @Test func aMergeIsSignedIfCommitsAre() async throws {
        try await withRepository { ground, git, repo, _ in
            try await plain("""
                git -C wt checkout -q .; mkdir -p .ssh; ssh-keygen -q -t ed25519 -N '' -C made-up -f .ssh/key
                cd repo; git config --global commit.gpgsign true; git config --global gpg.format ssh; git config --global user.signingkey ~/.ssh/key.pub
                git config gpg.ssh.program ~/bin/program
                """, ground)
            _ = try await git.mergeInto(target: "main", source: "feature", repoPath: repo)
            let commit = try await plain("git -C repo cat-file commit main", ground)
            #expect(commit.contains("BEGIN SSH SIGNATURE") && commit.contains("Merge branch 'feature'"), "\(commit)")
            #expect(commit.components(separatedBy: "parent ").count == 3)
            #expect(try await plain("git -C repo status --porcelain", ground) == "")
            #expect(try traces(ground).isEmpty)

            // Not left unsigned without a word.
            try await plain("git -C wt commit -q --no-gpg-sign --allow-empty -m again; echo x > repo/new; git -C repo add .; git -C repo commit -q --no-gpg-sign -m new; rm .ssh/key", ground)
            let before = try await plain("git -C repo rev-parse main", ground)
            await #expect(throws: (any Error).self) { try await git.mergeInto(target: "main", source: "feature", repoPath: repo) }
            #expect(try await plain("git -C repo rev-parse main && git -C repo status --porcelain", ground) == before)
        }
    }

    /// Merging again changes nothing, and must not write an older merge anew.
    @Test func anOlderMergeStaysAsItIs() async throws {
        try await withRepository { ground, git, repo, _ in
            try await plain("git -C repo merge -q --no-edit feature && git -C repo config commit.gpgsign true && git -C repo config gpg.format ssh", ground)
            let before = try await plain("git -C repo rev-parse main", ground)
            _ = try await git.mergeInto(target: "main", source: "feature", repoPath: repo)
            #expect(try await plain("git -C repo rev-parse main", ground) == before)
        }
    }

    private static let hasLFS = ["/opt/homebrew/bin/git-lfs", "/usr/local/bin/git-lfs"].contains(where: FileManager.default.isExecutableFile)

    /// Its programs write in `.git/lfs`, also to say what has changed.
    @Test(.enabled(if: hasLFS)) func largeFilesWork() async throws {
        try await withRepository { ground, git, repo, wt in
            try await plain("""
                export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; cd repo; git lfs install --skip-repo > /dev/null
                git lfs track '*.bin' > /dev/null; echo large > l.bin; git add .; git commit -qm lfs; git cat-file -p main:l.bin | grep -q oid
                """, ground)
            let new = wt + "2"
            try await git.createWorktree(repoPath: repo, worktreePath: new, branch: "new")
            #expect(ground.read("wt2/l.bin") == "large\n")
            #expect(try await !git.hasUncommittedChanges(repoPath: new))
            try ground.write("changed\n", to: "wt2/l.bin")
            #expect(try await git.hasUncommittedChanges(repoPath: new))
            #expect(await git.diffStat(repoPath: new)?.changedFiles == ["l.bin"])
        }
    }
}
