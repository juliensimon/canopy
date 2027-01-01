import Foundation
import Testing

/// The pre-commit hook and CI both read `.gitleaks.toml`. Without
/// `useDefault` a config file replaces gitleaks' rules instead of adding to
/// them, and ours had none: every scan passed, whatever it was given.
@Suite("Secret scan")
struct SecretScanTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().path
    private static let gitleaks = ["/opt/homebrew/bin/gitleaks", "/usr/local/bin/gitleaks"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test func theConfigKeepsTheDefaultRules() throws {
        let config = try String(contentsOfFile: Self.root + "/.gitleaks.toml", encoding: .utf8)
        #expect(config.contains("useDefault = true"))
    }

    @Test(.enabled(if: gitleaks != nil)) func aPlantedTokenIsFound() throws {
        let dir = NSTemporaryDirectory() + "canopy-leak-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // Made up here, so that this file holds nothing that looks like a token.
        let letters = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let token = "ghp" + "_" + String((0..<36).map { letters[($0 * 31 + 7) % letters.count] })
        try "token = \(token)\n".write(toFile: dir + "/leak.txt", atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(Self.gitleaks))
        process.arguments = ["dir", "--config", Self.root + "/.gitleaks.toml", "--redact", "--exit-code", "3", dir]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 3)
    }
}
