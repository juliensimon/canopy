import Foundation

/// Something Canopy saves, which can be read even when part of it is damaged.
protocol SavedValue: Codable, Sendable {
    /// How many parts could not be read and were left out.
    var lostPieces: Int { get }
    /// What to start from when none of it could be read.
    static var afterLosingEverything: Self { get }
    /// What can still be believed when this is the backup, one save older than
    /// what was lost.
    var asBackup: Self { get }
}

extension SavedValue {
    var asBackup: Self { self }
}

/// One file of saved state.
///
/// Canopy 2.0 keeps its files in `v2/`. The 1.x files next to that folder are
/// read once, when there is no 2.0 file yet, and never written: going back to an
/// older version must find what it left.
struct StateFile<Value: SavedValue>: Sendable {
    enum Loaded {
        case none
        case value(Value)
        /// Part of the file, or its backup, or nothing but a fresh start. The
        /// damaged file is kept at `damagedCopy`.
        case recovered(Value, damagedCopy: String)
        /// The file is there but could not be read or set aside. Writing now
        /// would destroy it.
        case failed(reason: String)
    }

    let path: String
    let legacyPath: String
    /// What the file holds, in words for the user: "tabs", "settings".
    let label: String

    init(_ name: String, label: String, configDir: String) {
        let dir = configDir as NSString
        path = (dir.appendingPathComponent("v2") as NSString).appendingPathComponent(name + ".json")
        legacyPath = dir.appendingPathComponent(name + ".json")
        self.label = label
    }

    func load() -> Loaded {
        let files = FileManager.default
        guard let source = [path, legacyPath].first(where: files.fileExists(atPath:)) else { return .none }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: source))
        } catch {
            return .failed(reason: error.localizedDescription)
        }
        let value = try? JSONDecoder().decode(Value.self, from: data)
        if let value, value.lostPieces == 0 { return .value(value) }

        let copy: String
        do {
            copy = try keepDamaged(data)
        } catch {
            return .failed(reason: error.localizedDescription)
        }
        let backup = files.contents(atPath: Self.backupPath(of: source))
            .flatMap { try? JSONDecoder().decode(Value.self, from: $0) }?.asBackup
        return .recovered(value ?? backup ?? .afterLosingEverything, damagedCopy: copy)
    }

    /// Replaces the file in one step, and keeps the version before it. The
    /// backup is only ever a file that reads completely.
    func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys // the same value is always the same bytes
        let data = try encoder.encode(value)
        try makeFolder()
        // An atomic write replaces a link with a file. People link these files
        // from a dotfiles folder, so write to what the link points at.
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let current = try? Data(contentsOf: target) {
            if current == data { return }
            if let old = try? JSONDecoder().decode(Value.self, from: current), old.lostPieces == 0 {
                try current.write(to: URL(fileURLWithPath: Self.backupPath(of: path)), options: .atomic)
            }
        }
        try data.write(to: target, options: .atomic)
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    }

    private static func backupPath(of path: String) -> String {
        (path as NSString).deletingPathExtension + ".backup.json"
    }

    /// Sets a damaged file aside, once: a file that stays damaged over several
    /// launches does not fill the folder.
    private func keepDamaged(_ data: Data) throws -> String {
        try makeFolder()
        let files = FileManager.default
        let folder = (path as NSString).deletingLastPathComponent
        let prefix = ((path as NSString).lastPathComponent as NSString).deletingPathExtension + ".damaged-"
        for name in try files.contentsOfDirectory(atPath: folder) where name.hasPrefix(prefix) {
            let existing = (folder as NSString).appendingPathComponent(name)
            if files.contents(atPath: existing) == data { return existing }
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let copy = (folder as NSString).appendingPathComponent(prefix + format.string(from: Date()) + ".json")
        try data.write(to: URL(fileURLWithPath: copy), options: .withoutOverwriting)
        return copy
    }
}

/// A list that keeps its good entries when one of them cannot be read.
struct LossyArray<Element: Codable & Sendable>: SavedValue {
    var elements: [Element]
    private(set) var lostPieces = 0

    static var afterLosingEverything: Self { Self([]) }

    init(_ elements: [Element]) { self.elements = elements }

    private struct Skipped: Decodable {
        init(from decoder: Decoder) {}
    }

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        elements = []
        while !list.isAtEnd {
            if let element = try? list.decode(Element.self) {
                elements.append(element)
            } else {
                _ = try list.decode(Skipped.self)
                lostPieces += 1
            }
        }
        // Nothing left is not a partly damaged list. Let the backup answer.
        if elements.isEmpty, lostPieces > 0 {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "no readable entry"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(elements)
    }
}

/// Held for as long as Canopy runs. Two copies on the same files would each
/// save over the other's tabs.
final class StateLock {
    private let descriptor: Int32

    /// Nil only when another copy of Canopy holds the lock. A folder that cannot
    /// be written is a different problem, and saving reports that one.
    init?(configDir: String) {
        let folder = (configDir as NSString).appendingPathComponent("v2")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // O_CLOEXEC: the shells Canopy starts must not hold the lock after it.
        descriptor = open((folder as NSString).appendingPathComponent("lock"), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            close(descriptor)
            return nil
        }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }
}
