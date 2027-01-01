import Foundation

/// Files with one JSON value per line, which four of the five agents write.
enum JSONLines {
    /// The first line, without reading the rest. Nil if it is not complete
    /// within `limit`; Codex puts its whole instructions there, about 20 KB.
    static func first(of path: String, limit: Int = 1 << 20) -> Data? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var line = Data()
        while line.count < limit, let part = try? file.read(upToCount: 64 << 10), !part.isEmpty {
            if let end = part.firstIndex(of: UInt8(ascii: "\n")) { return line + part[..<end] }
            line += part
        }
        return nil
    }
}
