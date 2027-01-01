import Foundation
import SwiftTerm

/// The matches Cmd+F lists, and which of them is highlighted.
///
/// SwiftTerm has a search of its own, but it only says how many matches there
/// are, skips some in wrapped lines with wide characters, and forgets where it
/// was whenever the program writes something. So the matches are found here,
/// with the cells they cover, and selected directly.
@MainActor
struct TerminalSearch {
    struct Match: Equatable {
        /// Rows are counted from the first line ever written, so a match keeps
        /// its position when the terminal drops old lines. `end` is the first
        /// cell after the match.
        let start, end: Position
        /// The match with about 30 characters on each side.
        let snippet: String
    }

    static let limit = 1000

    private(set) var matches: [Match] = []
    private(set) var index = 0
    /// False when the terminal has let go of the text and only the captured
    /// output still has it. There is nothing to highlight or scroll to then.
    private(set) var isInTerminal = true
    private var query = ""

    mutating func find(_ query: String, in view: TerminalView?, captured: @autoclosure () -> String) {
        self.query = query
        index = 0
        read(view, captured())
        highlight(in: view)
    }

    mutating func move(by delta: Int, in view: TerminalView?, captured: @autoclosure () -> String) {
        guard matches.indices.contains(index) else { return }
        let (current, wasInTerminal) = (matches[index].start, isInTerminal)
        read(view, captured())
        if wasInTerminal != isInTerminal || matches.isEmpty {
            index = 0
        } else {
            let next = matches.firstIndex { ($0.start.row, $0.start.col) >= (current.row, current.col) } ?? matches.count
            // With the match itself gone, the next one has taken its place.
            let isGone = next == matches.count || matches[next].start != current
            let target = isGone && delta > 0 ? next + delta - 1 : next + delta
            index = (target % matches.count + matches.count) % matches.count
        }
        highlight(in: view)
    }

    mutating func show(_ index: Int, in view: TerminalView?, captured: @autoclosure () -> String) {
        guard matches.indices.contains(index) else { return }
        self.index = index
        move(by: 0, in: view, captured: captured())
    }

    private mutating func read(_ view: TerminalView?, _ captured: @autoclosure () -> String) {
        matches = []
        isInTerminal = true
        guard !query.isEmpty else { return }
        if let view { matches = Self.matches(of: query, in: Self.lines(of: view.getTerminal())) }
        guard matches.isEmpty else { return }
        let lines = captured().split(separator: "\n", omittingEmptySubsequences: false)
        matches = Self.matches(of: query, in: lines.enumerated().map { Line(row: $0.offset, text: String($0.element)) })
        isInTerminal = matches.isEmpty
    }

    private func highlight(in view: TerminalView?) {
        guard let view else { return }
        view.selectNone()
        guard isInTerminal, matches.indices.contains(index) else { return }
        let buffer = view.getTerminal().buffer
        let match = matches[index], dropped = buffer.totalLinesTrimmed
        let row = match.start.row - dropped
        view.selection.setSelection(
            start: Position(col: match.start.col, row: row),
            end: Position(col: match.end.col, row: match.end.row - dropped))
        let rows = view.getTerminal().rows
        if view.canScroll, !(buffer.yDisp..<buffer.yDisp + rows).contains(row) { view.scrollTo(row: row - rows / 2) }
    }

    // MARK: - Lines

    private struct Line {
        let row: Int
        var text: String
        /// Where each character of `text` is, by its position in UTF-16. Empty
        /// for captured output, which has no cells. `after` is the next cell.
        var cells: [(offset: Int, at: Position, after: Position)] = []
    }

    /// The terminal's lines, with the ones it wrapped put back together.
    private static func lines(of terminal: Terminal) -> [Line] {
        var lines: [Line] = []
        var row = terminal.buffer.totalLinesTrimmed
        var next = terminal.getScrollInvariantLine(row: row)
        while let line = next {
            next = terminal.getScrollInvariantLine(row: row + 1)
            if !line.isWrapped || lines.isEmpty { lines.append(Line(row: row, text: "")) }
            let continuation = next.flatMap { $0.isWrapped ? $0 : nil }
            var end = continuation == nil ? line.getTrimmedLength() : line.count
            // A wide character that did not fit left the last cell empty.
            if let continuation, continuation.getWidth(index: 0) == 2, terminal.getCharacter(for: line[end - 1]) == "\u{0}" { end -= 1 }
            for col in 0..<end where line.getWidth(index: col) > 0 {
                let character = terminal.getCharacter(for: line[col])
                // Not col + width: the second half of a wide one can be overwritten.
                let after = (col + 1..<line.count).first { line.getWidth(index: $0) > 0 } ?? line.count
                lines[lines.count - 1].cells.append((
                    lines[lines.count - 1].text.utf16.count, Position(col: col, row: row),
                    after < line.count ? Position(col: after, row: row) : Position(col: 0, row: row + 1)))
                lines[lines.count - 1].text.append(character == "\u{0}" ? " " : character)
            }
            row += 1
        }
        return lines
    }

    private static func matches(of query: String, in lines: [Line]) -> [Match] {
        var matches: [Match] = []
        for line in lines {
            let text = line.text
            var from = text.startIndex
            while matches.count < limit,
                  let range = text.range(of: query, options: .caseInsensitive, range: from..<text.endIndex) {
                from = range.upperBound
                let first = range.lowerBound.utf16Offset(in: text), end = range.upperBound.utf16Offset(in: text)
                let start = line.cells.last { $0.offset <= first }?.at ?? Position(col: first, row: line.row)
                let after = line.cells.last { $0.offset < end }?.after ?? start
                matches.append(Match(start: start, end: after, snippet: snippet(of: text, around: range)))
            }
        }
        return matches
    }

    private static func snippet(of line: String, around range: Range<String.Index>) -> String {
        let start = line.index(range.lowerBound, offsetBy: -30, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(range.upperBound, offsetBy: 30, limitedBy: line.endIndex) ?? line.endIndex
        return (start > line.startIndex ? "…" : "") + line[start..<end] + (end < line.endIndex ? "…" : "")
    }
}
