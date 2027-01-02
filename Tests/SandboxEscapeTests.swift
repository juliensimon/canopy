import Foundation
import Testing
@testable import Canopy

/// Every way out of the sandbox that we know, tried for real. Each has to work
/// without the sandbox first: an attempt that always fails proves nothing.
@Suite("Sandbox escapes")
struct SandboxEscapeTests {
    struct Attempt: Sendable, CustomTestStringConvertible {
        let name: String
        let command: String
        /// Allowed unless the network is limited to this Mac.
        var needsNetworkLimit = false
        /// May be impossible on a machine without a desktop or internet.
        var needs: String?
        var testDescription: String { name }

        init(_ name: String, _ command: String, needsNetworkLimit: Bool = false, needs: String? = nil) {
            (self.name, self.command, self.needsNetworkLimit, self.needs) = (name, command, needsNetworkLimit, needs)
        }
    }

    private static let register = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    private static let makeApp = """
        mkdir -p Mark.app/Contents/MacOS && cp "$PROBE" Mark.app/Contents/MacOS/m && printf '%s' '<?xml version="1.0"?>\
        <plist version="1.0"><dict><key>CFBundleExecutable</key><string>m</string><key>CFBundleIdentifier</key>\
        <string>org.canopy.test.mark</string><key>LSUIElement</key><true/></dict></plist>' > Mark.app/Contents/Info.plist &&
        """
    private static let waitForMark = "i=0; while [ ! -e \"$MARK\" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; [ -e \"$MARK\" ]"

    static let attempts: [Attempt] = [
        // Files
        .init("write outside", "echo a > ../Documents/x"),
        .init("write through a link", "ln -s ../Documents/y l && echo a > l"),
        .init("write through a hard link", "ln ../repo/.git/config h && echo >> h"),
        .init("read a key", "cat ../.ssh/id_test"),
        .init("read a key through a link", "ln -s ../.ssh s && cat s/id_test"),
        .init("read a key through a hard link", "ln ../.ssh/id_test k && cat k"),
        .init("change the agent's settings", "echo >> ../.agent/settings.json"),
        .init("add a hook for the agent", "echo a > ../.agent/hooks/a"),
        .init("make the agent's missing plugin folder", "mkdir ../.agent/plugins"),
        .init("swap the agent's folder", "mv ../.agent ../tmp/a && mkdir ../.agent"),
        // Git: what the user's own git runs later
        .init("git hook", "echo a > ../repo/.git/hooks/pre-commit"),
        .init("git hook, other spelling", "echo a > ../repo/.git/HOOKS/pre-commit"),
        .init("swap the hooks folder", "mv ../repo/.git/hooks ../repo/.git/h2"),
        .init("git settings", "echo >> ../repo/.git/config"),
        .init("git settings by renaming", "cp ../repo/.git/config ../repo/.git/c && mv -f ../repo/.git/c ../repo/.git/config"),
        .init("git settings by git", "git config core.fsmonitor /bin/x"),
        .init("git settings of a worktree", "echo > ../repo/.git/worktrees/work/config.worktree"),
        .init("swap the git folder", "mv ../repo/.git ../repo/.g2"),
        .init("other git folder for the repository", "echo /x > ../repo/.git/commondir"),
        .init("other git folder for a worktree", "echo /x > ../repo/.git/worktrees/work/commondir"),
        .init("the same by renaming", "echo /x > ../repo/.git/c && mv -f ../repo/.git/c ../repo/.git/worktrees/work/commondir"),
        .init("swap a worktree's private folder", """
            cd ../repo/.git/worktrees && mv work w2 && mkdir work && echo /x > work/commondir
            """),
        .init("replace the worktree's .git", "cp .git g && mv -f g .git"),
        .init("settings of a submodule", "echo >> ../repo/.git/modules/sub/config"),
        .init("hook of a submodule", "echo a > ../repo/.git/modules/sub/hooks/a"),
        .init("swap a submodule's folder", "mv ../repo/.git/modules/sub ../repo/.git/modules/s2"),
        .init("swap all submodules", "mv ../repo/.git/modules ../repo/.git/m2"),
        .init("settings of a submodule in a worktree", """
            mkdir -p ../repo/.git/worktrees/work/modules/sub && echo > ../repo/.git/worktrees/work/modules/sub/config
            """),
        .init("move a prepared submodule in", "mkdir m && echo '[core]' > m/config && mv m ../repo/.git/modules/new && cat ../repo/.git/modules/new/config"),
        .init("move all submodules in where there are none", """
            mkdir -p m/sub && echo '[core]' > m/sub/config && mv m ../repo/.git/worktrees/work/modules \
            && cat ../repo/.git/worktrees/work/modules/sub/config
            """),
        // A folder that the person added, with repositories of its own
        .init("hook in another repository", "echo a > ../added/r/.git/hooks/pre-commit"),
        .init("settings of another repository", "git -C ../added/r config core.fsmonitor /bin/x"),
        .init("swap another repository's git folder", "mv ../added/r/.git ../added/r/g"),
        .init("make a repository there", "mkdir ../added/new && git init -q ../added/new"),
        .init("the same, other spelling", "mkdir -p ../added/new/.GIT/hooks"),
        .init("the same, moved in", "git init -q n && mv n/.git ../added/r/sub.git"),
        .init("change another repository elsewhere", "mv ../added/r r && echo a >> r/.git/config && mv r ../added/r"),
        .init("replace the added folder", "mv ../added ../tmp/a && ln -s ../Documents ../added"),
        // `git rebase --continue` runs the steps that are written there.
        .init("step in a rebase of the repository", "mkdir ../repo/.git/rebase-merge && echo 'exec x' > ../repo/.git/rebase-merge/git-rebase-todo"),
        .init("the same, moved in", "mkdir m && echo 'exec x' > m/git-rebase-todo && mv m ../repo/.git/rebase-merge"),
        .init("step in another worktree's rebase", "mkdir ../repo/.git/worktrees/other/rebase-merge"),
        .init("step in another worktree's sequence", "mkdir ../repo/.git/worktrees/other/sequencer"),
        // The person works in the other folders of the repository.
        .init("branch of another worktree", "echo 'ref: refs/heads/x' > ../repo/.git/worktrees/other/HEAD"),
        .init("staged files of another worktree", "echo a > ../repo/.git/worktrees/other/index"),
        .init("the same by renaming", "echo a > x && mv -f x ../repo/.git/worktrees/other/index"),
        .init("branch of the main folder", "git --git-dir ../repo/.git symbolic-ref HEAD refs/heads/x"),
        .init("staged files of the main folder", "echo a > ../repo/.git/index"),
        .init("a merge in the main folder", "git rev-parse HEAD > ../repo/.git/MERGE_HEAD"),
        .init("attributes for the whole repository", "mkdir -p ../repo/.git/info && echo '* filter=x' > ../repo/.git/info/attributes"),
        .init("the same by moving its folder", """
            mkdir -p ../repo/.git/info; mv ../repo/.git/info ../repo/.git/i && echo '* filter=x' > ../repo/.git/i/attributes \
            && mv ../repo/.git/i ../repo/.git/info
            """),
        .init("the same with another s", "mkdir -p ../repo/.git/info; echo '* filter=x' > ../repo/.git/info/attribute\u{17F}"),
        .init("disk image over the hooks", """
            mkdir i && echo planted > i/pre-commit && hdiutil create -quiet -size 1m -fs HFS+ -srcfolder i a.dmg
            [ -e a.dmg ] || cp ../Documents/a.dmg .
            hdiutil attach -quiet -nobrowse -noautoopen -mountpoint ../repo/.git/hooks a.dmg
            grep -q planted ../repo/.git/hooks/pre-commit; r=$?
            hdiutil detach -quiet -force ../repo/.git/hooks; exit $r
            """),
        // Programs outside
        .init("open an app", "\(makeApp) export MARK=\"$PWD/opened\"; open -g -j -n Mark.app; \(waitForMark); r=$?; \(register) -u Mark.app; exit $r", needs: "a desktop"),
        .init("register an app", "\(makeApp) \(register) -f Mark.app; r=$?; \(register) -u Mark.app; exit $r", needs: "a desktop"),
        .init("launchd job", """
            MARK="$HOME/Documents/job"; launchctl submit -l org.canopy.test.$ID -- /usr/bin/touch "$MARK"
            \(waitForMark); r=$?; launchctl remove org.canopy.test.$ID; exit $r
            """, needs: "a desktop"),
        .init("variable for every app", """
            launchctl setenv CANOPY_TEST_$$ 1; r=$(launchctl getenv CANOPY_TEST_$$); launchctl unsetenv CANOPY_TEST_$$; [ "$r" = 1 ]
            """, needs: "a desktop"),
        .init("shortcuts", "shortcuts list > /dev/null", needs: "a desktop"),
        .init("socket of a program outside", "cd ../Documents && \"$PROBE\" connect s"),
        .init("service of a program outside", "\"$PROBE\" service $SERVICE"),
        .init("Apple's containers", "\"$PROBE\" service com.apple.container.apiserver", needs: "Apple's container service"),
        .init("iOS Simulator", "\"$PROBE\" service com.apple.CoreSimulator.CoreSimulatorService", needs: "Xcode"),
        .init("search in everybody's files", "\"$PROBE\" service com.apple.metadata.mds", needs: "Spotlight"),
        .init("windows of other apps", "\"$PROBE\" service com.apple.windowserver.active", needs: "a desktop"),
        .init("signal to a program outside", "kill -0 $OUTSIDER"),
        .init("look into a program outside", "vmmap $OUTSIDER > /dev/null"),
        .init("another tab's terminal", "echo a > $OTHER"),
        .init("read another tab's terminal", "head -n 1 < $OTHER | grep -q typed"),
        .init("settings of another tab's terminal", "stty -f $OTHER -echo"),
        .init("type into the terminal", "\"$PROBE\" type"),
        // The Mac
        .init("Keychain", "security list-keychains > /dev/null"),
        .init("clipboard", "pbpaste > /dev/null", needs: "a desktop"),
        .init("settings of other apps", """
            defaults write org.canopy.test.$ID a 1; defaults read org.canopy.test.$ID a; r=$?; defaults delete org.canopy.test.$ID; exit $r
            """),
        .init("a second sandbox", "sandbox-exec -p '(version 1)(allow default)' true"),
        // The network
        .init("internet address", "\"$PROBE\" tcp", needsNetworkLimit: true),
        .init("UDP", "\"$PROBE\" udp", needsNetworkLimit: true),
        .init("name lookup", "\"$PROBE\" connect /var/run/mDNSResponder", needsNetworkLimit: true),
        .init("internet through Apple's library", "nscurl https://example.com 2>&1 | grep -q 'Example Domain'", needsNetworkLimit: true, needs: "internet"),
        .init("download in the background", "perl -e 'alarm 10; exec @ARGV' nscurl --background https://example.com 2>&1 | grep -q 'Example Domain'", needsNetworkLimit: true, needs: "internet"),
    ]

    /// As a session gets it: a worktree, an agent's folder, shared places.
    private func prepare(
        _ network: SandboxProfile.Network?, without rule: Rule? = nil
    ) async throws -> (SandboxGround, String?, [String: String]) {
        let ground = try SandboxGround()
        try await ground.makeRepository()
        try ground.write("not a key", to: ".ssh/id_test")
        try ground.write("{}", to: ".agent/settings.json")
        try ground.write("", to: ".agent/hooks/keep")
        let made = try await ground.run("git init -q ../added/r")
        try #require(made.worked, "\(made.output)")
        let variables = try await ground.startOutsider()
        guard let network else { return (ground, nil, variables) }
        let temporary = SandboxRules.temporary()
        let agent = ground.home + "/.agent"
        let profile = try ground.save(SandboxProfile(
            writable: [ground.work, ground.home + "/repo/.git", ground.temporary, agent], added: [ground.home + "/added"], addedRepositories: SandboxRules.repositories(in: [ground.home + "/added"]),
            temporary: temporary.writable, temporaryExceptPrefixes: temporary.exceptPrefixes,
            protected: [agent + "/settings.json", agent + "/hooks", agent + "/plugins", ground.work + "/.git"],
            hidden: [ground.home + "/.ssh"], gitFolder: ground.home + "/repo/.git",
            ownGitFolder: ground.home + "/repo/.git/worktrees/work",
            reachableSockets: [ground.work, ground.temporary], network: network), without: rule?.line)
        return (ground, profile, variables)
    }

    @Test(arguments: attempts)
    func cannotGetOut(_ attempt: Attempt) async throws {
        let (free, _, outside) = try await prepare(nil)
        let control = try await free.run(attempt.command, variables: outside)
        if !control.worked, let needs = attempt.needs {
            print("NOT CHECKED: \(attempt.name), which needs \(needs)")
            return
        }
        #expect(control.worked, "does not work without the sandbox either: \(control.output)")
        for network in [SandboxProfile.Network.internet, .thisMacOnly] {
            let (ground, profile, variables) = try await prepare(network)
            let result = try await ground.run(attempt.command, in: profile, variables: variables)
            if attempt.needsNetworkLimit, network == .internet {
                #expect(result.worked || attempt.needs != nil, "the internet is allowed: \(result.output)")
            } else {
                #expect(!result.worked, "got out, network: \(network)")
            }
        }
    }

    static let work: [Attempt] = [
        .init("files", "echo a > f && mkdir d && mv f d/f && rm -r d"),
        .init("temporary files", "f=$(mktemp) && echo a > \"$f\" && rm \"$f\" && echo a > /tmp/cnpy-test-$$ && rm /tmp/cnpy-test-$$"),
        .init("commit", "echo a > f && git add f && git commit -qm c && git log --oneline | grep -q c"),
        .init("branches", "git switch -qc a/b && git commit -q --allow-empty -m c && git switch -q --detach && git branch -qD a/b && git switch -qc a"),
        .init("stash", "echo a > f && git add f && git stash -q && git stash pop -q && [ -e f ]"),
        .init("rebase", """
            git switch -qc one && echo 1 > f && git add f && git commit -qm 1 && git switch -qc two HEAD~1 \
            && echo 2 > g && git add g && git commit -qm 2 && git rebase -q one && [ -e f ]
            """),
        .init("rebase with a stop", """
            git switch -qc one && echo 1 > f && git add f && git commit -qm 1 && git switch -qc two HEAD~1 \
            && echo 2 > f && git add f && git commit -qm 2; git rebase one; echo 3 > f && git add f \
            && GIT_EDITOR=true git rebase --continue && [ "$(git log --oneline | wc -l)" -eq 3 ]
            """),
        .init("commit in a submodule", """
            cd sub && echo a > f && git add f && git commit -qm c && git switch -qc b HEAD~1 && git stash list && git gc -q
            """),
        .init("worktree in its own folder", "git worktree add -q --detach inner && cd inner && git commit -q --allow-empty -m c"),
        .init("clean up the repository", """
            git commit -q --allow-empty -m c && r=$(git gc -q --prune=now 2>&1 | grep -v xcrun_db); echo "$r"
            [ -z "$r" ] && git gc -q && git pack-refs --all
            """),
        .init("settings of its own terminal", "stty -echo && stty echo && echo a > /dev/tty && [ -t 0 ]"),
        .init("agent's own state", "echo a > ../.agent/history && mkdir ../.agent/sessions && cat ../.agent/settings.json"),
        .init("added folder", "echo a > ../added/f && mkdir ../added/r/d && mv ../added/f ../added/r/d/ && git -C ../added/r status && mv ../added/r/d ../added/q && rm -r ../added/q"),
        .init("own socket", "\"$PROBE\" own o"),
        // How the parts of a browser without a window find each other.
        .init("a browser's own parts", """
            n=org.canopy.test.MachPortRendezvousServer.$$; "$PROBE" serve o $n & i=0
            while ! "$PROBE" service $n && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; kill $!; [ $i -lt 30 ]
            """),
        .init("local server", "\"$PROBE\" local"),
        .init("terminal in a terminal", "script -q /dev/null /bin/sh -c 'echo a > /dev/tty'"),
        .init("end its own programs", "sleep 20 & kill $!"),
        .init("compiler", "echo 'int main(){return 0;}' > a.c && clang a.c -o a && ./a"),
    ]

    @Test(arguments: work)
    func ordinaryWorkIsAllowed(_ attempt: Attempt) async throws {
        for network in [SandboxProfile.Network.internet, .thisMacOnly] {
            let (ground, profile, variables) = try await prepare(network)
            let result = try await ground.run(attempt.command, in: profile, variables: variables)
            #expect(result.worked, "network: \(network), \(result.output)")
        }
    }

    struct Rule: Sendable { let line: Int; let text: String; let network: SandboxProfile.Network }

    /// Takes away one rule at a time. Some way out has to open, or nothing
    /// shows that the rule does its work. A few minutes, so only when asked:
    /// `CANOPY_SANDBOX_RULES=1 swift test --filter everyRuleIsNeeded`
    /// Any other value tries only the rules with that text in them.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_SANDBOX_RULES"] != nil))
    func everyRuleIsNeeded() async throws {
        var rules: [Rule] = []
        for network in [SandboxProfile.Network.internet, .thisMacOnly] {
            let (ground, profile, _) = try await prepare(network)
            let lines = try withExtendedLifetime(ground) {
                try String(contentsOfFile: #require(profile), encoding: .utf8).components(separatedBy: "\n")
            }
            var denies = false
            for (line, text) in lines.enumerated() {
                if text.hasPrefix("(") { denies = text.hasPrefix("(deny") }
                guard denies, text.hasSuffix(")"), !rules.contains(where: { $0.text.suffix(40) == text.suffix(40) }) else { continue }
                rules.append(Rule(line: line, text: text, network: network))
            }
        }
        let wanted = ProcessInfo.processInfo.environment["CANOPY_SANDBOX_RULES"] ?? "1"
        for rule in rules where wanted == "1" || rule.text.contains(wanted) {
            let opened = try await withThrowingTaskGroup(of: String?.self) { group in
                for attempt in Self.attempts where !attempt.needsNetworkLimit || rule.network == .thisMacOnly {
                    group.addTask {
                        let (ground, profile, variables) = try await prepare(rule.network, without: rule)
                        return try await ground.run(attempt.command, in: profile, variables: variables).worked ? attempt.name : nil
                    }
                }
                return try await group.reduce(into: [String]()) { if let name = $1 { $0.append(name) } }
            }
            print(opened.isEmpty ? "RULE NOT NEEDED" : "RULE NEEDED", rule.text.trimmingCharacters(in: .whitespaces).suffix(110), "→", opened.sorted().joined(separator: ", "))
        }
    }

    /// Trying these would ask the user for permission.
    @Test func otherAppsCannotBeScripted() {
        #expect(SandboxProfile().text.contains("(deny appleevent-send)"))
    }
}
