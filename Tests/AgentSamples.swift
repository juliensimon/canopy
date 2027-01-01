import Foundation
import SQLite3
import Testing
@testable import Canopy

/// The same short conversation with each agent, as its real program saved it:
/// "use a tool", one shell command, "ALL DONE after the tool."
struct AgentSample {
    let kind: AgentKind
    let id: String
    let environment: AgentEnvironment
    /// The file that says what was said. For Vibe, its folder.
    let path: String
    let folder = "/work"

    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/agents").path

    /// Puts the sample where the agent would have saved it under `home`.
    init(_ kind: AgentKind, in home: String) throws {
        let fm = FileManager.default
        environment = AgentEnvironment(home: home)
        self.kind = kind
        let uuid = "01a2d11c-0726-7843-84e6-f24802a49f31"
        switch kind {
        case .codex:
            id = uuid
            path = environment.folder(kind) + "/sessions/2027/01/01/rollout-2027-01-01T12-56-44-\(uuid).jsonl"
        case .vibe:
            id = "e406159f-7580-426f-abf9-4fd21bf75719"
            path = environment.folder(kind) + "/logs/session/unified/\(id)"
        case .pi:
            id = "459b15dc-3a47-41b6-9d12-7bd723fd171a"
            path = environment.folder(kind) + "/sessions/--work--/2027-01-01T11-56-44-851Z_\(id).jsonl"
        case .opencode:
            id = "ses_d2ee3f5aeffeqzQy1wKEikZgpJ"
            path = environment.folder(kind) + "/opencode.db"
        default:
            id = uuid
            path = environment.folder(kind) + "/projects/-work/\(uuid).jsonl"
        }
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        switch kind {
        case .vibe: try fm.copyItem(atPath: Self.fixtures + "/vibe", toPath: path)
        case .opencode: try Self.run(String(contentsOfFile: Self.fixtures + "/opencode.sql", encoding: .utf8), in: path)
        default: try fm.copyItem(atPath: Self.fixtures + "/\(kind.rawValue).jsonl", toPath: path)
        }
    }

    static func run(_ sql: String, in database: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        #expect(sqlite3_open(database, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }

    var adapter: any AgentAdapter { Agents.adapter(for: kind)! }

    func read() async throws -> [TranscriptMessage] {
        try await adapter.transcript(id: id, folder: folder, in: environment)
    }

    func stamp() -> String? { adapter.transcriptStamp(id: id, folder: folder, in: environment) }

    /// Adds bytes to the end, as an agent does.
    func append(_ bytes: some Sequence<UInt8>, to file: String? = nil) throws {
        let handle = try #require(FileHandle(forWritingAtPath: file ?? path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(bytes))
    }
}

/// A temporary home folder, removed afterwards.
func withAgentHome<T: Sendable>(isolation: isolated (any Actor)? = #isolation, _ body: (String) async throws -> T) async throws -> T {
    let home = NSTemporaryDirectory() + "canopy-agents-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: home) }
    return try await body(home)
}
