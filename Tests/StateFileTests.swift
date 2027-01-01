import Testing
import Foundation
@testable import Canopy

/// What Canopy saves must outlive a damaged file, a value it does not know, and
/// a trip back to an older version. In 1.2.1 one unknown word in `sessions.json`
/// emptied the whole window, and quitting then made that permanent.
@Suite("Saved state")
@MainActor
struct StateFileTests {
    private let fm = FileManager.default

    private func makeDir() throws -> String {
        let dir = NSTemporaryDirectory() + "canopy-state-\(UUID().uuidString)"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, _ path: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func session(_ name: String, extra: String = "", createdAt: String = "1") -> String {
        #"{"id":"\#(UUID().uuidString)","name":"\#(name)","workingDirectory":"/tmp","createdAt":\#(createdAt)\#(extra)}"#
    }

    private func damagedCopies(in dir: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: dir + "/v2")) ?? []).filter { $0.contains(".damaged-") }
    }

    @Test func oldFilesAreNeverWritten() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        let old = "[" + session("old tab") + "]"
        try write(old, dir + "/sessions.json")

        let state = AppState(configDir: dir)
        state.loadSessions()
        state.createSession(name: "new tab", directory: "/tmp")
        state.saveSessionsBeforeTermination()

        #expect(try String(contentsOfFile: dir + "/sessions.json", encoding: .utf8) == old)
        #expect(try fm.contentsOfDirectory(atPath: dir).sorted() == ["sessions.json", "v2"])
        let next = AppState(configDir: dir)
        next.loadSessions()
        #expect(next.sessions.map(\.name) == ["old tab", "new tab"])
    }

    @Test func oneBadEntryKeepsTheOthers() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write("[" + [session("a"), session("b", createdAt: #""x""#), session("c")].joined(separator: ",") + "]",
                  dir + "/v2/sessions.json")

        let state = AppState(configDir: dir)
        state.loadSessions()

        #expect(state.sessions.map(\.name) == ["a", "c"])
        #expect(damagedCopies(in: dir).count == 1)
        #expect(state.stateProblem?.contains("tabs") == true)
    }

    @Test func unknownSandboxKeepsTheTabAndItsName() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write("[" + session("a", extra: #","sandboxBackend":"future""#) + "," + session("b") + "]",
                  dir + "/v2/sessions.json")

        let state = AppState(configDir: dir)
        state.loadSessions()
        #expect(state.sessions.count == 2)
        #expect(state.sessions.first?.sandboxBackend == nil)
        #expect(state.sessions.first?.unknownSandbox == "future")
        #expect(state.stateProblem == nil)

        state.saveSessions()
        let next = AppState(configDir: dir)
        next.loadSessions()
        #expect(next.sessions.first?.unknownSandbox == "future")
        #expect(next.sessions.last?.unknownSandbox == nil)
    }

    /// A project and the global settings can name a sandbox this version does
    /// not know too. Reading that as "no sandbox" starts the agent unprotected.
    @Test func unknownSandboxIsRememberedEverywhere() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write(#"[{"id":"\#(UUID().uuidString)","name":"p","repositoryPath":"/tmp/p","sandboxBackend":"future"}]"#,
                  dir + "/v2/projects.json")
        try write(#"{"sandboxBackend":7}"#, dir + "/v2/settings.json")

        let state = AppState(configDir: dir)
        state.loadProjects()
        #expect(state.projects.first?.unknownSandbox == "future")
        #expect(state.settings.unknownSandbox != nil)
    }

    @Test func truncatedFileFallsBackToTheBackup() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        let first = AppState(configDir: dir)
        first.createSession(name: "a", directory: "/tmp")
        first.createSession(name: "b", directory: "/tmp")
        let path = dir + "/v2/sessions.json"
        let whole = try Data(contentsOf: URL(fileURLWithPath: path))
        try whole.prefix(whole.count / 2).write(to: URL(fileURLWithPath: path))
        let backup = try Data(contentsOf: URL(fileURLWithPath: dir + "/v2/sessions.backup.json"))

        let state = AppState(configDir: dir)
        state.loadSessions()

        #expect(state.sessions.map(\.name) == ["a"])
        #expect(state.stateProblem != nil)
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir + "/v2/sessions.backup.json")) == backup)
        #expect(damagedCopies(in: dir).count == 1)
    }

    @Test func emptyFileDoesNotReplaceTheBackup() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        let first = AppState(configDir: dir)
        first.createSession(name: "a", directory: "/tmp")
        first.createSession(name: "b", directory: "/tmp")
        try Data().write(to: URL(fileURLWithPath: dir + "/v2/sessions.json"))

        // Two launches, each quitting normally, is what used to lose everything.
        for _ in 1...2 {
            let state = AppState(configDir: dir)
            state.loadSessions()
            #expect(state.sessions.map(\.name) == ["a"])
            state.saveSessionsBeforeTermination()
            let backup = try Data(contentsOf: URL(fileURLWithPath: dir + "/v2/sessions.backup.json"))
            #expect(try JSONDecoder().decode([SessionInfo].self, from: backup).map(\.name) == ["a"])
        }
    }

    @Test func unreadableFileIsNotOverwrittenOnQuit() throws {
        let dir = try makeDir()
        let path = dir + "/v2/sessions.json"
        defer { chmod(path, 0o600); try? fm.removeItem(atPath: dir) }
        let text = "[" + session("a") + "]"
        try write(text, path)
        chmod(path, 0)

        let state = AppState(configDir: dir)
        state.loadSessions()
        #expect(state.stateProblem != nil)
        state.createSession(name: "b", directory: "/tmp")
        state.saveSessionsBeforeTermination()

        chmod(path, 0o600)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == text)
    }

    @Test func failedWriteIsShown() throws {
        let dir = try makeDir()
        defer { chmod(dir + "/v2", 0o700); try? fm.removeItem(atPath: dir) }
        try fm.createDirectory(atPath: dir + "/v2", withIntermediateDirectories: true)
        chmod(dir + "/v2", 0o500)

        let state = AppState(configDir: dir)
        #expect(state.stateProblem == nil)
        state.createSession(name: "a", directory: "/tmp")
        #expect(state.sessions.count == 1)
        #expect(state.stateProblem?.contains("tabs") == true)
    }

    @Test func damagedSettingsDoNotTurnTheSandboxOff() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write(#"{"sandboxBackend":"appleContainer","claudeFlags":"--model opus","notifyOnFinish":"yes"}"#,
                  dir + "/v2/settings.json")

        let state = AppState(configDir: dir)
        #expect(state.settings.sandboxBackend == .appleContainer)
        #expect(state.settings.claudeFlags == "--model opus")
        #expect(state.settings.notifyOnFinish == true)
        #expect(state.settings.unknownSandbox == nil)
        #expect(state.stateProblem?.contains("settings") == true)
        #expect(damagedCopies(in: dir).count == 1)
    }

    /// With nothing readable, the plain defaults would mean "sandbox off".
    @Test func unreadableSettingsDoNotTurnTheSandboxOff() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write("{not json", dir + "/v2/settings.json")
        let state = AppState(configDir: dir)
        #expect(state.settings.unknownSandbox != nil)
        #expect(damagedCopies(in: dir).count == 1)
    }

    /// The backup is one save older. If that save turned the sandbox on, the
    /// backup says "Off", and nobody can tell.
    @Test func aBackupCannotTurnTheSandboxOff() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        let first = AppState(configDir: dir)
        var settings = first.settings
        settings.claudeFlags = "--model haiku"
        #expect(first.saveSettings(settings))
        settings.sandboxBackend = .appleContainer
        #expect(first.saveSettings(settings))
        try write("{", dir + "/v2/settings.json")

        let state = AppState(configDir: dir)
        #expect(state.settings.claudeFlags == "--model haiku")
        #expect(state.settings.unknownSandbox != nil)
    }

    /// Changing another setting is not choosing a sandbox.
    @Test func anUnrelatedSaveKeepsTheUnknownSandbox() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write(#"{"sandboxBackend":"future"}"#, dir + "/v2/settings.json")
        let state = AppState(configDir: dir)
        var settings = state.settings
        settings.claudeFlags = "--model haiku"
        #expect(state.saveSettings(settings))
        #expect(AppState(configDir: dir).settings.unknownSandbox == "future")

        settings.sandboxBackend = .off
        #expect(state.saveSettings(settings))
        #expect(AppState(configDir: dir).settings.unknownSandbox == nil)
    }

    @Test func quittingBeforeTheTabsLoadKeepsThem() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        AppState(configDir: dir).createSession(name: "a", directory: "/tmp")
        AppState(configDir: dir).saveSessionsBeforeTermination()
        let state = AppState(configDir: dir)
        state.loadSessions()
        #expect(state.sessions.map(\.name) == ["a"])
    }

    @Test func aPromptWithoutAStarIsStillAPrompt() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write(#"[{"id":"\#(UUID().uuidString)","title":"t","body":"b"}]"#, dir + "/prompts.json")
        let state = AppState(configDir: dir)
        state.loadPrompts()
        #expect(state.prompts.map(\.title) == ["t"])
        #expect(state.prompts.first?.isStarred == false)
    }

    /// People keep their settings in a dotfiles folder.
    @Test func aLinkedFileStaysALink() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        try write("{}", dir + "/dotfiles/settings.json")
        try fm.createDirectory(atPath: dir + "/v2", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: dir + "/v2/settings.json", withDestinationPath: dir + "/dotfiles/settings.json")

        let state = AppState(configDir: dir)
        var settings = state.settings
        settings.claudeFlags = "--model haiku"
        #expect(state.saveSettings(settings))

        #expect(try String(contentsOfFile: dir + "/dotfiles/settings.json", encoding: .utf8).contains("haiku"))
        #expect(try fm.destinationOfSymbolicLink(atPath: dir + "/v2/settings.json") == dir + "/dotfiles/settings.json")
    }

    @Test func secondCopyCannotTakeTheLock() throws {
        let dir = try makeDir()
        defer { try? fm.removeItem(atPath: dir) }
        var first = StateLock(configDir: dir)
        #expect(first != nil)
        #expect(StateLock(configDir: dir) == nil)

        // A shell started meanwhile must not keep it after Canopy is gone.
        // Not `Process`, which closes inherited files by itself. The terminal's
        // shells do not.
        var shell: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("20"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&shell, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        defer { kill(shell, SIGKILL); waitpid(shell, nil, 0) }
        first = nil
        #expect(StateLock(configDir: dir) != nil)
    }

    /// A folder that cannot hold a lock is reported when saving fails. It is
    /// not another copy of Canopy.
    @Test func noLockFolderIsNotASecondCopy() throws {
        let dir = try makeDir()
        defer { chmod(dir, 0o700); try? fm.removeItem(atPath: dir) }
        chmod(dir, 0o500)
        #expect(StateLock(configDir: dir) != nil)
    }
}
