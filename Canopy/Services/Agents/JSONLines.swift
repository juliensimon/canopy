import Foundation

/// Files with one JSON value per line, which four of the five agents write.
/// They can be over 100 MB, grow while they are read, and end mid-character.
enum JSONLines {
    /// Calls `body` with each line from `start` on, reading a part of the file at
    /// a time. The bytes are only valid during the call. Returns where the last
    /// line that was complete ended.
    @discardableResult
    static func forEach(in path: String, from start: Int = 0, lineLimit: Int = 256 << 20, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        // Without O_NONBLOCK, opening a pipe waits for someone to write to it.
        let file = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, isFile(info) else { throw CocoaError(.fileReadUnknown) }
        guard lseek(file, off_t(start), SEEK_SET) == start else { throw CocoaError(.fileReadUnknown) }

        var end = start
        var started: [UInt8] = []
        var part = [UInt8](repeating: 0, count: 1 << 20)
        while case let count = read(file, &part, part.count), count > 0 {
            end += count
            // Foundation's JSON objects would otherwise pile up until the end.
            try autoreleasepool {
                try part.withUnsafeBytes { bytes in
                    var rest = bytes[..<count]
                    while let end = newline(in: rest) {
                        if started.isEmpty {
                            try body(UnsafeRawBufferPointer(rebasing: rest[..<end]))
                        } else {
                            started.append(contentsOf: rest[..<end])
                            try started.withUnsafeBytes(body)
                            started.removeAll(keepingCapacity: true)
                        }
                        rest = rest[(end + 1)...]
                    }
                    started.append(contentsOf: rest)
                    guard started.count <= lineLimit else { throw CocoaError(.fileReadTooLarge) }
                }
            }
        }
        if !started.isEmpty { try started.withUnsafeBytes(body) }
        return end - started.count
    }

    private static func newline(in bytes: Slice<UnsafeRawBufferPointer>) -> Int? {
        guard let start = UnsafeRawBufferPointer(rebasing: bytes).baseAddress, !bytes.isEmpty,
              let found = memchr(start, 0x0A, bytes.count) else { return nil }
        return bytes.startIndex + (UnsafeRawPointer(found) - start)
    }

    /// A cheap look before decoding a line, which costs far more.
    static func contains(_ line: UnsafeRawBufferPointer, _ text: StaticString) -> Bool {
        guard let start = line.baseAddress else { return false }
        return memmem(start, line.count, text.utf8Start, text.utf8CodeUnitCount) != nil
    }

    /// Nil for a line that is not an object, such as one still being written.
    static func object(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard !line.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
    }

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

    private static func isFile(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFREG }

    /// Changes when the file does. Nil when there is no such file, or it is
    /// something else, such as a pipe.
    static func stamp(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, isFile(info) else { return nil }
        return "\(info.st_ino)-\(info.st_size)-\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }
}
