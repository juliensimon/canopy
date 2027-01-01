import Foundation

/// What a coding agent says it is doing, as reported through the terminal with
/// OSC 7501 (the Program Status Protocol).
///
/// Everything here is pure: bytes in, values out. `TerminalSession` owns the
/// terminal side and decides what a status means for the tab.
enum AgentState: String, Sendable {
    case idle, working, blocked, done, error
}

/// What a blocked agent is waiting for.
enum AgentBlockReason: String, Sendable {
    case permission, question, auth
}

struct AgentStatus: Equatable, Sendable {
    let state: AgentState
    /// Only ever set while `state` is `.blocked`.
    let reason: AgentBlockReason?
    /// Already cleaned for display by the parser; see `AgentStatusReport.displayText`.
    let message: String?
    let app: String?

    /// The one source of user-facing status text: tooltips and notifications
    /// both use it, so they cannot drift apart.
    var summary: String {
        switch state {
        case .idle: return "Idle"
        case .working: return "Working"
        case .done: return "Just Finished"
        case .blocked: return Self.join(blockedLabel, message)
        case .error: return Self.join("Error", message)
        }
    }

    private var blockedLabel: String {
        switch reason {
        case .permission: return "Needs permission"
        case .question: return "Has a question"
        case .auth: return "Needs you to sign in"
        case nil: return "Waiting for your input"
        }
    }

    private static func join(_ label: String, _ message: String?) -> String {
        message.map { "\(label): \($0)" } ?? label
    }
}

/// One OSC 7501 message.
enum AgentStatusReport: Equatable, Sendable {
    /// "Do you support this?" Agents stay silent until it is answered.
    case query
    /// `id` names a record. "" is the root one, which is all Claude uses.
    case update(id: String, AgentStatus)
    /// Removes a record and everything below it. "" removes them all.
    case clear(id: String)

    /// Same limits as SwiftTerm 2.0's own parser, so Canopy can switch to it
    /// without any agent's reports starting to read differently.
    private enum Limit {
        static let payload = 4087
        static let encodedMessage = 2732
        static let id = 128
        static let idSegments = 8
        static let name = 32
        static let displayedMessage = 200
    }

    /// Parses what follows `7501;`. Returns nil for anything malformed: a bad
    /// report must leave the previous status standing, not invent a new one.
    static func parse(_ payload: ArraySlice<UInt8>) -> AgentStatusReport? {
        guard payload.count <= Limit.payload else { return nil }
        if payload.elementsEqual("?".utf8) { return .query }

        var fields: [String: String] = [:]
        for pair in payload.split(separator: UInt8(ascii: ":")) {
            guard let equals = pair.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let key = trimmed(pair[..<equals])
            let value = trimmed(pair[pair.index(after: equals)...])
            // Checked before the character filter below: a skipped id would
            // turn a sub-record's report into one that overwrites the root.
            if key == "id", !isValidId(value) { return nil }
            guard value.utf8.allSatisfy(isValueByte) else { continue }
            fields[key] = value
        }

        let id = fields["id"] ?? ""
        if fields["state"] == "clear" { return .clear(id: id) }
        guard let state = fields["state"].flatMap(AgentState.init(rawValue:)) else { return nil }

        // A message that cannot be read costs only the message. The state is
        // what turns the tab amber.
        let message = fields["msg"].flatMap(decodeMessage).flatMap(displayText)
        if let app = fields["app"], app.utf8.count > Limit.name { return nil }

        return .update(id: id, AgentStatus(
            state: state,
            reason: state == .blocked ? fields["kind"].flatMap(AgentBlockReason.init(rawValue:)) : nil,
            message: message,
            app: fields["app"]
        ))
    }

    /// Makes agent-supplied text safe to show outside the terminal grid.
    /// Control characters become spaces. Format characters are dropped: they
    /// are invisible, and a direction override can make a command read as a
    /// different one.
    static func displayText(_ raw: String) -> String? {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control: scalars.append(" ")
            case .format: continue
            default: scalars.append(scalar)
            }
        }
        let collapsed = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Scalars, not characters: one character can carry endless accents.
        let capped = String(String.UnicodeScalarView(collapsed.unicodeScalars.prefix(Limit.displayedMessage)))
        return capped.isEmpty ? nil : capped
    }

    private static func decodeMessage(_ encoded: String) -> String? {
        guard encoded.utf8.count <= Limit.encodedMessage else { return nil }
        // Padding is optional in the protocol and required by Foundation.
        let padding = String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        // Lossy on purpose: an agent may cut a long message mid-character.
        return Data(base64Encoded: encoded + padding).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func trimmed(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isValueByte(_ byte: UInt8) -> Bool {
        isNameByte(byte) || [UInt8(ascii: ","), UInt8(ascii: "/"), UInt8(ascii: "=")].contains(byte)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "+"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }

    private static func isValidId(_ id: String) -> Bool {
        guard id.utf8.count <= Limit.id else { return false }
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        return segments.count <= Limit.idSegments && segments.allSatisfy {
            (1...Limit.name).contains($0.utf8.count) && $0.utf8.allSatisfy(isNameByte)
        }
    }
}

/// The records one terminal currently holds.
///
/// Claude reports everything at the root. Codex files an approval under its
/// own id, so a session's status has to be worked out across records.
struct AgentStatusRecords: Equatable, Sendable {
    static let maximumRecords = 64

    private struct Record: Equatable, Sendable {
        let id: String
        let status: AgentStatus
        /// A finish is shown once, for a moment. After that it reads as idle.
        var finishSeen = false
    }

    /// Oldest update first. Small enough that a linear scan is fine.
    private var records: [Record] = []

    mutating func apply(_ report: AgentStatusReport) {
        switch report {
        case .query:
            break
        case .update(let id, let status):
            // Agents repeat themselves when they redraw. That is not news.
            let finishSeen = records.contains { $0.id == id && $0.status == status && $0.finishSeen }
            records.removeAll { $0.id == id }
            if records.count == Self.maximumRecords { records.removeFirst() }
            records.append(Record(id: id, status: status, finishSeen: finishSeen))
        case .clear(let id):
            records.removeAll { id.isEmpty || $0.id == id || $0.id.hasPrefix(id + "/") }
        }
    }

    /// Anything blocked wins, because that is the state that needs you. Then
    /// the agent's own overall status, then whatever spoke last.
    var effective: AgentStatus? {
        guard let record = records.last(where: { $0.status.state == .blocked })
            ?? records.last(where: { $0.id.isEmpty })
            ?? records.last else { return nil }
        guard record.finishSeen else { return record.status }
        return AgentStatus(state: .idle, reason: nil, message: nil, app: record.status.app)
    }

    mutating func markFinishesSeen() {
        for i in records.indices where records[i].status.state == .done { records[i].finishSeen = true }
    }
}
