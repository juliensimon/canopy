import Foundation
import Testing
@testable import Canopy

/// What the profile says, tried for real: the text alone proves nothing.
@Suite("Sandbox profile")
struct SandboxProfileTests {
    /// In SBPL a quote in a folder name could end the string and add a rule.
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

    @Test func thePrivatePlacesOfTheMacAreListed() {
        let home = "/Users/x"
        let secrets = SandboxRules.secrets(home: home)
        for path in [".ssh", ".aws", ".gnupg", ".netrc", ".config/gh", ".config/canopy", ".zsh_history", ".npmrc", "Library/Keychains", "Library/Application Support/Google/Chrome"] {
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
