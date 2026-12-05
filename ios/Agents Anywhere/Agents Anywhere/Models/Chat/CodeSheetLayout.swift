import CoreGraphics
import Foundation

/// Pure geometry for the expanded code sheet: the logical lines and the
/// number gutter the 2026-12-05 official captures measured.
///
/// The sheet renders one row per logical line, so wrapped continuations keep
/// no number and start at the same x — exactly what the capture shows.
nonisolated enum CodeSheetLayout {
    /// The sheet's content leading edge (header and body).
    static let contentLeading: CGFloat = 16
    /// The line-number column is right-aligned at 21 pt from the sheet's
    /// leading edge.
    static let lineNumberRightEdge: CGFloat = 21
    /// Code ink starts at 39.3 pt.
    static let codeLeadingEdge: CGFloat = 39.3
    /// JetBrains Mono 11 pt advance per digit (0.6 em).
    static let lineNumberAdvance: CGFloat = 6.6
    /// Space between the number column and the code column.
    static var gutterGap: CGFloat { codeLeadingEdge - lineNumberRightEdge }

    /// Split on `\n` while keeping blank lines. A single trailing newline is
    /// the file terminator, not an extra numbered line.
    static func lines(of code: String) -> [String] {
        let normalized = code.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if normalized.hasSuffix("\n"), lines.count > 1, lines.last == "" {
            lines.removeLast()
        }
        return lines.isEmpty ? [""] : lines
    }

    static func numberColumnWidth(lineCount: Int) -> CGFloat {
        let digits = max(1, String(max(1, lineCount)).count)
        return CGFloat(digits) * lineNumberAdvance
    }

    /// Leading inset before the right-aligned number column, its width, and
    /// the gap to the code column.
    static func gutter(lineCount: Int) -> (leading: CGFloat, width: CGFloat, gap: CGFloat) {
        let width = numberColumnWidth(lineCount: lineCount)
        return (max(0, lineNumberRightEdge - width), width, gutterGap)
    }
}
