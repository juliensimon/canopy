import Foundation

/// Finds Claude Code session IDs stored on disk and resolves the on-disk
/// project directory Claude Code uses to namespace its session logs.
///
/// Claude Code stores session transcripts as JSONL files in:
///   ~/.claude/projects/{encoded-path}/{session-uuid}.jsonl
///
/// Claude Code 2.x encodes its resolved cwd with `[^a-zA-Z0-9]` → "-"
/// (verified against the shipped binary), e.g.
///   /Users/julien/my_proj.v2 → -Users-julien-my-proj-v2
/// It does so per UTF-16 unit, so an emoji becomes two dashes, and cuts names
/// over 200 characters, adding a hash.
///
/// This is the single source of truth for the encoding — `SessionCostService`
/// and `ClaudeTranscriptLoader` route through here. If Claude Code ever
/// changes the encoding, fix it once.
enum ClaudeSessionFinder {

    /// Returns the on-disk directory where Claude Code stores JSONL session
    /// logs for the given working directory.
    static func projectDirectory(for directory: String, claudeFolder: String = standardClaudeFolder) -> String {
        let expanded = (directory as NSString).expandingTildeInPath
        // realpath, not NSString.resolvingSymlinksInPath: Claude encodes
        // process.cwd(), which is /private/tmp/... for /tmp paths.
        let resolved = SandboxBackend.realResolvedPath(expanded)
        let encoded = String(resolved.utf16.map { unit -> Character in
            switch UInt8(exactly: unit).map(Unicode.Scalar.init) {
            case .some(let scalar) where ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar):
                return Character(scalar)
            default:
                return "-"
            }
        })
        let projects = (claudeFolder as NSString).appendingPathComponent("projects") as NSString
        guard encoded.count > 200 else { return projects.appendingPathComponent(encoded) }
        // The hash is Claude's own business. Look for the one folder it can be.
        let start = encoded.prefix(200) + "-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: projects as String)) ?? []
        let matches = names.filter { $0.hasPrefix(start) && !$0.dropFirst(start.count).contains("-") }
        return projects.appendingPathComponent(matches.count == 1 ? matches[0] : String(start))
    }

    static var standardClaudeFolder: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
    }

    // ISO8601DateFormatter is thread-safe for parsing, so a shared instance is
    // fine across the off-main parsing in ActivityDataService and SessionCostService.
    private nonisolated(unsafe) static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private nonisolated(unsafe) static let iso8601NoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Parses a Claude Code JSONL timestamp. Real logs appear both with and
    /// without fractional seconds, so try the fractional formatter first and
    /// fall back. Single source of truth for both forms.
    static func parseTimestamp(_ timestamp: String) -> Date? {
        iso8601.date(from: timestamp) ?? iso8601NoFrac.date(from: timestamp)
    }

    /// Returns the most recent Claude session ID for the given working directory.
    static func findLatestSessionId(for directory: String, claudeFolder: String = standardClaudeFolder) -> String? {
        let projectDir = projectDirectory(for: directory, claudeFolder: claudeFolder)
        let fm = FileManager.default

        guard fm.fileExists(atPath: projectDir) else { return nil }

        do {
            let files = try fm.contentsOfDirectory(atPath: projectDir)
            let jsonlFiles = files.filter { $0.hasSuffix(".jsonl") }

            // Sort by modification date (newest first)
            let sorted = jsonlFiles.compactMap { filename -> (String, Date)? in
                let path = (projectDir as NSString).appendingPathComponent(filename)
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let modDate = attrs[.modificationDate] as? Date else { return nil }
                return (filename, modDate)
            }.sorted { $0.1 > $1.1 }

            // Return the UUID from the newest file
            guard let newest = sorted.first else { return nil }
            let sessionId = (newest.0 as NSString).deletingPathExtension
            // Validate it looks like a UUID
            if UUID(uuidString: sessionId) != nil {
                return sessionId
            }
            return nil
        } catch {
            return nil
        }
    }
}
