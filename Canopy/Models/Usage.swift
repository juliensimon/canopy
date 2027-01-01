import Foundation

/// Tokens in the same four parts for every agent. Agents name these
/// differently, and some count the cached part inside the input.
struct TokenCount: Codable, Equatable, Sendable {
    /// Sent for the first time, and not written to the cache.
    var input = 0
    var cacheWrite = 0
    /// Sent again, and found in the cache.
    var cacheRead = 0
    /// Reasoning included.
    var output = 0

    /// Re-reading the cache is shown apart. It is most of what is sent, and
    /// says more about how long conversations are than how much was done.
    var used: Int { input + cacheWrite + output }

    static func + (a: Self, b: Self) -> Self { a.combined(b, +) }
    static func - (a: Self, b: Self) -> Self { a.combined(b, -) }
    static func += (a: inout Self, b: Self) { a = a + b }

    func combined(_ other: Self, _ combine: (Int, Int) -> Int) -> Self {
        TokenCount(input: combine(input, other.input), cacheWrite: combine(cacheWrite, other.cacheWrite),
                   cacheRead: combine(cacheRead, other.cacheRead), output: combine(output, other.output))
    }
}

/// One request to a model.
struct TokenEvent: Sendable {
    /// The same wherever the request is found again.
    let id: String
    let date: Date
    let model: String
    let count: TokenCount
}

/// The requests of one conversation.
struct ConversationUsage: Sendable {
    let key: String
    /// Started by the agent, not by the user.
    var isHelper = false
    var requests: [TokenEvent]
    /// Where to read on next time. Nil when the file has to be read whole.
    var end: Int?
}

enum UsagePeriod: CaseIterable, Sendable {
    case twelveWeeks, week, all

    /// Nil for all time. Twelve weeks start on a Monday, as the heatmap does.
    func start(now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .week: return calendar.date(byAdding: .day, value: -6, to: today)
        case .twelveWeeks:
            let sinceMonday = (calendar.component(.weekday, from: today) + 5) % 7
            return calendar.date(byAdding: .day, value: -sinceMonday - 11 * 7, to: today)
        case .all: return nil
        }
    }
}

struct UsageReport: Sendable {
    var total = TokenCount()
    /// Most used first.
    var byAgent: [(agent: AgentKind, count: TokenCount)] = []
    var byModel: [(model: String, count: TokenCount)] = []
    /// Tokens used, by hours since 1970. All of them, whatever the period.
    var hourly: [Int: Int] = [:]
    var sessions = 0
    /// In the last 7 days, whatever the period.
    var recentSessions = 0
    var busiestDay: (day: Date, tokens: Int)?
    /// Part of `total`.
    var subagentTokens: [AgentKind: Int] = [:]
    /// What could not be counted, in words.
    var unreadable: [AgentKind: String] = [:]
    var updatedAt: Date?

    /// Tokens used in each hour of each day, for the heatmap. It shows twelve
    /// weeks at most.
    func days(_ period: UsagePeriod, now: Date = Date(), calendar: Calendar = .current) -> [(day: Date, hours: [Int])] {
        let shown: UsagePeriod = period == .week ? .week : .twelveWeeks
        guard let start = shown.start(now: now, calendar: calendar) else { return [] }
        var days = (0..<(shown == .week ? 7 : 12 * 7)).map { offset in
            (day: calendar.date(byAdding: .day, value: offset, to: start) ?? start, hours: [Int](repeating: 0, count: 24))
        }
        for (hour, tokens) in hourly {
            let date = Date(timeIntervalSince1970: Double(hour) * 3600)
            guard date >= start, let day = calendar.dateComponents([.day], from: start, to: date).day,
                  days.indices.contains(day) else { continue }
            days[day].hours[calendar.component(.hour, from: date)] += tokens
        }
        return days
    }
}

/// Formats a token count as an abbreviated string: 1.2T, 2.5G, 142.3M, 24.7K, 850.
func abbreviatedTokenCount(_ count: Int) -> String {
    if count >= 1_000_000_000_000 {
        return String(format: "%.1fT", Double(count) / 1_000_000_000_000.0)
    } else if count >= 1_000_000_000 {
        return String(format: "%.1fG", Double(count) / 1_000_000_000.0)
    } else if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000.0)
    } else if count >= 1_000 {
        return String(format: "%.1fK", Double(count) / 1_000.0)
    } else {
        return "\(count)"
    }
}

/// A name under which versions of a model are added together.
///
/// Derived from the shape of the id, never from a list of families: a list
/// filed every new family under a name that said nothing.
func modelFamily(_ id: String) -> String {
    // What is written when there is no model is not a name.
    guard let name = id.split(separator: "/", omittingEmptySubsequences: false).last, !name.isEmpty,
          id != "unknown", !id.hasPrefix("<") else { return id }

    func capitalized(_ word: some StringProtocol) -> String { word.prefix(1).uppercased() + word.dropFirst() }

    if let claude = name.range(of: "claude-", options: .caseInsensitive) {
        // claude-opus-4-7, and claude-3-opus-20240229 before that: the family is
        // the first part with a letter.
        let parts = name[claude.upperBound...].lowercased().split(whereSeparator: { "-[:".contains($0) })
        return parts.first { $0.contains(where: \.isLetter) }.map(capitalized) ?? id
    }
    if name.lowercased().hasPrefix("gpt-") {
        let parts = name.dropFirst(4).split(separator: "-")
        return "GPT-" + parts.map(capitalized).joined(separator: " ")
    }
    return capitalized(name)
}
