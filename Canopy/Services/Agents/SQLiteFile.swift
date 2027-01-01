import Foundation
import SQLite3

/// Reads another program's database without changing it or waiting for it.
final class SQLiteFile {
    struct Failure: Error { let message: String }
    private var database: OpaquePointer?

    init(_ path: String) throws {
        let result = sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK else {
            defer { sqlite3_close(database) }
            throw Failure(message: String(cString: sqlite3_errmsg(database)))
        }
        sqlite3_busy_timeout(database, 500)
    }

    deinit { sqlite3_close(database) }

    /// All rows, with every value as text.
    func rows(_ sql: String, _ values: [String] = []) throws -> [[String?]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        func fail() -> Failure { Failure(message: String(cString: sqlite3_errmsg(database))) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw fail() }
        for (index, value) in values.enumerated() {
            // -1 as a pointer: SQLite takes a copy.
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var rows: [[String?]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
                })
            case SQLITE_DONE: return rows
            default: throw fail()
            }
        }
    }
}
