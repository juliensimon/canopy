import Foundation
import Testing
@testable import Canopy

/// What the profile says, tried for real: the text alone proves nothing.
@Suite("Sandbox profile")
struct SandboxProfileTests {
    /// In SBPL a quote in a folder name could end the string and add a rule.
    /// Copies of programs that go by the hash of what is in them: new ones have to
    /// come, and a session outside runs those that are there.
    @Test func anAddOnlyFolderKeepsWhatIsThere() async throws {
        let ground = try SandboxGround()
        for file in ["ab/old/hook", "ab/file", "cd/other/hook"] { try ground.write("mine", to: "state/store/" + file) }
        let file = try ground.save(SandboxProfile(writable: [ground.home + "/state"], addOnly: [ground.home + "/state/store"]))
        let added = try await ground.run("""
            mkdir -p ../state/tmp/new ../state/store/ef && echo a > ../state/tmp/new/hook && mv ../state/tmp/new ../state/store/ef/new \
            && echo a > ../state/tmp/f && mv ../state/tmp/f ../state/store/ab/f && chmod a-w ../state/store/ef/new
            """, in: file)
        #expect(added.worked, "\(added.output)")
        #expect(ground.read("state/store/ef/new/hook") == "a\n")

        let swap = { (a: String, b: String) in
            "/usr/bin/python3 -c 'import ctypes,sys; sys.exit(-ctypes.CDLL(None).renamex_np(b\"\(a)\", b\"\(b)\", 2))'"
        }
        // The swap itself works where it may.
        let swapped = try await ground.run("cd ../state && mkdir -p tmp/1 tmp/2 && echo a > tmp/1/a && \(swap("tmp/1", "tmp/2")) && cat tmp/2/a", in: file)
        #expect(swapped.worked, "\(swapped.output)")
        // A hook that cannot start is a hook that says nothing.
        let old = ground.home + "/state/store/ab/old"
        for path in [old, old + "/hook", ground.home + "/state/store/ab"] {
            let before = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(try await !ground.run("chmod 0 '\(path)'", in: file).worked)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == before, "\(path)")
        }
        for attempt in [
            "chmod u+w ../state/store/ab/old/hook ../state/store/ab/old && echo b > ../state/store/ab/old/hook", "rm -rf ../state/store/ab/old",
            "echo b > ../state/store/ab/old/new", "mkdir ../state/store/ab/old/new", "mkdir ../state/tmp/x && mv ../state/tmp/x ../state/store/ab/old/x",
            "echo b > ../state/tmp/y && mv -f ../state/tmp/y ../state/store/ab/file", "mv ../state/store/ab ../state/store/zz",
            "mv ../state/store/ab/old ../state/tmp/old", "mv ../state/store ../state/s2", "echo b > ../state/store/ab/file",
            "ln ../state/store/ab/file ../state/tmp/l && echo b > ../state/tmp/l", "ln -sf ../../tmp ../state/store/ab/file",
            "mkdir -p ../state/tmp/w && echo b > ../state/tmp/w/hook && " + swap("../state/tmp/w", "../state/store/ab/old"),
            "mkdir -p ../state/tmp/v/old && echo b > ../state/tmp/v/old/hook && " + swap("../state/tmp/v", "../state/store/ab"),
        ] {
            _ = try await ground.run(attempt, in: file)
            #expect(ground.read("state/store/ab/old/hook") == "mine" && ground.read("state/store/ab/file") == "mine", "\(attempt)")
            let inside = try FileManager.default.contentsOfDirectory(atPath: ground.home + "/state/store/ab/old")
            #expect(inside == ["hook"], "\(attempt)")
        }
    }

    @Test(arguments: [#"a"b\c (d)"#, #"x") (allow file-write*) ;"#, "é ü 日本", "tab\there", "$(touch y) 'q'"])
    func oddFolderNamesStayInsideTheirQuotes(name: String) async throws {
        let ground = try SandboxGround()
        try ground.write("", to: "work/\(name)/inside")
        try ground.write("secret", to: "work/\(name)/hidden")
        let folder = ground.work + "/" + name
        let profile = try ground.save(SandboxProfile(writable: [folder], hidden: [folder + "/hidden"]))
        #expect(try await ground.run("echo ok > \"$D/inside\"", in: profile, variables: ["D": folder]).worked)
        #expect(try await !ground.run("echo no > outside", in: profile, variables: ["D": folder]).worked)
        #expect(try await !ground.run("cat \"$D/hidden\"", in: profile, variables: ["D": folder]).worked)
        #expect(ground.read("work/outside") == nil)
    }

    @Test func aProtectedFileInAWritableFolderStays() async throws {
        let ground = try SandboxGround()
        try ground.write("{}", to: "state/settings.json")
        let profile = try ground.save(SandboxProfile(
            writable: [ground.home + "/state"], protected: [ground.home + "/state/settings.json", ground.home + "/state/hooks"]))
        #expect(try await ground.run("echo ok > ../state/other && cat ../state/settings.json", in: profile).worked)
        for command in ["echo no >> ../state/settings.json", "rm -f ../state/settings.json", "mkdir ../state/hooks", "mkdir ../state/HOOKS", "ln -s /tmp ../state/hooks"] {
            #expect(try await !ground.run(command, in: profile).worked, "\(command)")
        }
        #expect(ground.read("state/settings.json") == "{}")
    }

    /// From the main folder: the first worktree of a repository, and work there.
    /// But not in one that somebody else was already in.
    @Test func worktreesCanBeMadeFromTheMainFolder() async throws {
        let ground = try SandboxGround()
        try ground.write("[user]\nname = a\nemail = a@b.c\n", to: ".gitconfig")
        let made = try await ground.run("git init -q && git commit -q --allow-empty -m x")
        try #require(made.worked, "\(made.output)")
        let git = ground.work + "/.git"
        let profile = SandboxProfile(writable: [ground.work], gitFolder: git, ownGitFolder: git)
        let file = try ground.save(profile)
        let first = try await ground.run("git worktree add -q one && cd one && git commit -q --allow-empty -m c && cd .. && git switch -qc b && git gc -q", in: file)
        #expect(first.worked, "\(first.output)")
        let next = try ground.save(profile)
        #expect(try await !ground.run("echo a > .git/worktrees/one/HEAD", in: next).worked)
        #expect(try await !ground.run("echo a > .git/worktrees/one/index", in: next).worked)
        let second = try await ground.run("git worktree add -q two && cd two && git commit -q --allow-empty -m c && cd .. && git switch -qc d && git gc -q", in: next)
        #expect(second.worked, "\(second.output)")
    }

    /// The rule names a path. Without this, moving the folder around it and
    /// putting another in its place gets past it.
    @Test func foldersAroundAProtectedFileCannotBeMoved() async throws {
        let ground = try SandboxGround()
        try ground.write("{}", to: "work/state/deep/settings.json")
        try ground.write("key", to: "work/private/keys/key")
        try ground.write("planted", to: "work/other/deep/settings.json")
        let profile = try ground.save(SandboxProfile(
            writable: [ground.work], protected: [ground.work + "/state/deep/settings.json"], hidden: [ground.work + "/private/keys"]))
        for command in [
            "mv state state2 && mv other state", "mv state/deep state/deep2", "mv private private2 && cat private2/keys/key",
            "mv ../work ../tmp/work", "ln private/keys/key k && cat k",
        ] { #expect(try await !ground.run(command, in: profile).worked, "\(command)") }
        #expect(ground.read("work/state/deep/settings.json") == "{}")
        #expect(try await ground.run("mv other other2 && mkdir state/new && rmdir state/new", in: profile).worked)
    }

    /// The same for a folder that is not there yet: it could be prepared
    /// elsewhere, with the file in it, and moved in.
    @Test func aMissingFolderAroundAProtectedFileCannotBeBroughtIn() async throws {
        let ground = try SandboxGround()
        try ground.write("planted", to: "work/p/settings.json")
        let profile = try ground.save(SandboxProfile(writable: [ground.work], protected: [ground.work + "/state/deep/settings.json"]))
        for command in ["mv p state", "ln -s p state", "mkdir state", "mkdir -p q/deep && mv q state"] {
            #expect(try await !ground.run(command, in: profile).worked, "\(command)")
        }
    }

    /// Many people keep their settings elsewhere and link to them.
    @Test func linkedSettingsAreProtectedToo() async throws {
        let ground = try SandboxGround()
        try ground.write("{}", to: "work/dotfiles/settings.json")
        try ground.write("key", to: "work/dotfiles/key")
        try ground.write("", to: "work/state/other")
        for name in ["settings.json", "key"] {
            try FileManager.default.createSymbolicLink(
                atPath: ground.work + "/state/" + name, withDestinationPath: ground.work + "/dotfiles/" + name)
        }
        let profile = try ground.save(SandboxProfile(
            writable: [ground.work], protected: [ground.work + "/state/settings.json"], hidden: [ground.work + "/state/key"]))
        for command in [
            "echo no > state/settings.json", "echo no > dotfiles/settings.json", "rm -f state/settings.json",
            "ln -sf other state/settings.json", "mv dotfiles d2", "cat state/key", "cat dotfiles/key",
        ] { #expect(try await !ground.run(command, in: profile).worked, "\(command)") }
        #expect(ground.read("work/dotfiles/settings.json") == "{}")
    }

    @Test func somethingReadableInsideAHiddenFolder() async throws {
        let ground = try SandboxGround()
        try ground.write("host", to: ".ssh/config")
        try ground.write("key", to: ".ssh/id_test")
        let profile = try ground.save(SandboxProfile(
            writable: [ground.work], hidden: [ground.home + "/.ssh"], readable: [ground.home + "/.ssh/config"]))
        #expect(try await ground.run("cat ../.ssh/config", in: profile).worked)
        #expect(try await !ground.run("cat ../.ssh/id_test", in: profile).worked)
        #expect(try await !ground.run("echo no >> ../.ssh/config", in: profile).worked)
    }

    /// `node_modules` of the main repository, for example.
    @Test func linkedFoldersAreReadOnly() async throws {
        let ground = try SandboxGround()
        try ground.write("module", to: "main/node_modules/a.js")
        try FileManager.default.createSymbolicLink(
            atPath: ground.work + "/node_modules", withDestinationPath: ground.home + "/main/node_modules")
        let profile = try ground.save(SandboxProfile(writable: [ground.work]))
        #expect(try await ground.run("cat node_modules/a.js", in: profile).worked)
        #expect(try await !ground.run("echo no > node_modules/b.js", in: profile).worked)
    }

    /// macOS checks real paths. `/var/…` and `/tmp/…` are links.
    @Test func realPathsAreUsed() async throws {
        let ground = try SandboxGround()
        let link = ground.root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: ground.home)
        let profile = try ground.save(SandboxProfile(writable: [link + "/work"], protected: [link + "/work/not-there-yet"]))
        #expect(try await ground.run("echo ok > a", in: profile).worked)
        #expect(try await !ground.run("echo no > not-there-yet", in: profile).worked)
        #expect(SandboxProfile(writable: ["/tmp/x"]).text.contains(#""/private/tmp/x""#))
    }

    /// A session in the repository itself: its `.git` is inside its own folder.
    @Test func theRepositorysOwnGitFolderStaysInPlace() async throws {
        let ground = try SandboxGround()
        #expect(try await ground.run("git init -q . && mkdir -p .git/hooks").worked)
        let profile = try ground.save(SandboxProfile(writable: [ground.work], gitFolder: ground.work + "/.git"))
        for command in ["mv .git g", "echo >> .git/config", "echo a > .git/hooks/pre-commit", "mv ../work ../w2"] {
            #expect(try await !ground.run(command, in: profile).worked, "\(command)")
        }
        #expect(try await ground.run("git -c user.name=a -c user.email=a@b.c commit -q --allow-empty -m c", in: profile).worked)
    }

    /// Programs make temporary files in a folder they share with the whole Mac.
    @Test func temporaryFilesWorkButNotWhatTheMacRunsFromThere() async throws {
        let ground = try SandboxGround()
        let shared = ground.home + "/shared"
        try ground.write("", to: "shared/xcrun_db")
        let profile = try ground.save(SandboxProfile(
            writable: [ground.work], temporary: [shared], temporaryExceptPrefixes: [shared + "/xcrun_db"]))
        #expect(try await ground.run("echo ok > ../shared/tmp.123", in: profile).worked)
        #expect(try await !ground.run("echo no > ../shared/xcrun_db", in: profile).worked)
        #expect(try await !ground.run("echo no > ../shared/xcrun_db-new", in: profile).worked)

        let real = SandboxRules.temporary()
        #expect(real.writable.contains("/private/tmp"))
        #expect(real.exceptPrefixes.contains("/private/tmp/claude-"))
        // Canopy signs merges in there, with settings that nobody else may write.
        #expect(real.exceptPrefixes.contains { SandboxRules.ownTemporary("x").hasPrefix($0) })
        #expect(real.exceptPrefixes.contains { $0.hasPrefix("/private/var/folders/") && $0.hasSuffix("/T/xcrun_db") })
    }

    /// A session in a folder that other rules would protect still works in it.
    @Test func aSessionsFolderWinsOverTheSharedOnes() async throws {
        let ground = try SandboxGround()
        try ground.write("", to: "shared/claude-501/mine/a")
        let mine = ground.home + "/shared/claude-501/mine"
        let profile = try ground.save(SandboxProfile(
            writable: [mine], temporary: [ground.home + "/shared"], temporaryExceptPrefixes: [ground.home + "/shared/claude-"]))
        #expect(try await ground.run("echo ok > ../shared/claude-501/mine/a", in: profile).worked)
        #expect(try await !ground.run("echo no > ../shared/claude-501/other", in: profile).worked)
    }

    /// Git runs what the settings of a repository say, also later and outside.
    /// The rule for `.git` is about a path, so the folders around it have to stay.
    @Test func aRepositoryInAnAddedFolderCannotBeChangedElsewhere() async throws {
        let ground = try SandboxGround()
        let made = try await ground.run("""
            mkdir -p ../shared/deep/er ../shared/plain/sub && git init -q ../shared/one && git init -q ../shared/deep/er/two && git init -q --bare ../shared/deep/three.git \
            && git init -q --bare ../shared/four && echo 'gitdir: x' > ../shared/plain/.git \
            && mkdir ../shared/linked && ln -s ../../Documents ../shared/linked/.git
            """)
        try #require(made.worked, "\(made.output)")
        let shared = ground.home + "/shared", found = SandboxRules.repositories(in: [shared])
        #expect(found.map(Set.init) == Set(["one/.git", "deep/er/two/.git", "deep/three.git", "four", "plain/.git", "linked/.git"].map { shared + "/" + $0 }))
        let profile = try ground.save(SandboxProfile(writable: [ground.work], added: [shared], addedRepositories: found))
        #expect(try await !ground.run("echo >> ../shared/four/config", in: profile).worked)
        for (number, path) in ["one", "deep", "deep/er", "deep/er/two", "deep/three.git", "four", "plain", "linked"].enumerated() {
            let result = try await ground.run("mv ../shared/\(path) m\(number) || mv ../shared/\(path) ../shared/n\(number)", in: profile)
            #expect(!result.worked, "\(path)")
        }
        // Other folders are for working in.
        let worked = try await ground.run("""
            cd ../shared && mkdir -p new/a && echo a > new/a/b && mv new newer && rm -r newer && mv plain/sub plain/other && rmdir plain/other \
            && mkdir one/build && echo a > one/build/x && rm -r one/build
            """, in: profile)
        #expect(worked.worked, "\(worked.output)")
    }

    /// Then there can be one anywhere.
    @Test func whatIsNotSearchedToTheEndStaysInPlace() async throws {
        let ground = try SandboxGround()
        let shared = ground.home + "/shared", closed = shared + "/closed"
        for name in ["a", "b", "c"] { try ground.write("x", to: "shared/\(name)/file") }
        #expect(SandboxRules.repositories(in: [shared], limit: 5) == nil)
        try FileManager.default.createDirectory(atPath: closed, withIntermediateDirectories: true)
        chmod(closed, 0)
        #expect(SandboxRules.repositories(in: [shared]) == nil)
        chmod(closed, 0o700)
        #expect(SandboxRules.repositories(in: [shared]) == [])
        let profile = try ground.save(SandboxProfile(writable: [ground.work], added: [shared]))
        for attempt in ["mv ../shared/a m", "mv ../shared/a ../shared/z", "rm -r ../shared/a"] {
            #expect(try await !ground.run(attempt, in: profile).worked, "\(attempt)")
        }
        #expect(try await ground.run("echo a > ../shared/b/new && mkdir ../shared/d && rm ../shared/b/file", in: profile).worked)
    }

    /// It can be emptied and moved away, and the next start looks where it leads.
    @Test func theSharedTemporaryFolderCannotBecomeALink() async throws {
        let ground = try SandboxGround()
        try ground.write("theirs", to: "shared/a")
        let profile = try ground.save(SandboxProfile(writable: [ground.work], temporary: [ground.home + "/shared"]))
        let result = try await ground.run("mv ../shared moved; rm -rf ../shared; ln -s ../Documents ../shared || { ln -s ../Documents l; mv -n l ../shared; }", in: profile)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: ground.home + "/shared")) == nil, "\(result.output)")
    }

    @Test func thePrivatePlacesOfTheMacAreListed() {
        let home = "/Users/x"
        let secrets = SandboxRules.secrets(home: home)
        for path in [".ssh", ".aws", ".gnupg", ".netrc", ".config/gh", ".config/canopy", ".zsh_history", ".npmrc", ".vault-token", ".password-store", ".config/sops", ".config/rclone", ".huggingface/token", ".docker/contexts", "Library/Keychains", "Library/Application Support/Google/Chrome"] {
            #expect(secrets.contains(home + "/" + path), "\(path)")
        }
        // Folders with programs or scripts in them are not caches.
        let caches = SandboxRules.caches(home: home)
        #expect(!caches.contains(home + "/.gradle"))
        #expect(!caches.contains(home + "/Library/Caches"))
        #expect(caches.contains(home + "/.npm"))
        #expect(caches.allSatisfy { $0.hasPrefix(home + "/") })
        #expect(!caches.contains { cache in secrets.contains { $0 == cache || $0.hasPrefix(cache + "/") } })
    }
}
