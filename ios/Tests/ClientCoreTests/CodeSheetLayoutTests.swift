import Foundation
import Testing
@testable import ClientCore

/// The expanded code sheet numbers logical lines: blank lines keep their
/// number, wrapped continuations never get one, and the gutter stays pinned
/// to the measured right edge regardless of digit count.
@Suite("Expanded code sheet layout")
struct CodeSheetLayoutTests {
    @Test("blank lines are kept and numbered")
    func blankLinesKept() {
        #expect(CodeSheetLayout.lines(of: "a\n\nb") == ["a", "", "b"])
        #expect(CodeSheetLayout.lines(of: "a\r\nb") == ["a", "b"])
    }

    @Test("a trailing newline is a terminator, not an extra line")
    func trailingNewline() {
        #expect(CodeSheetLayout.lines(of: "a\nb\n") == ["a", "b"])
        #expect(CodeSheetLayout.lines(of: "a\n") == ["a"])
        #expect(CodeSheetLayout.lines(of: "a") == ["a"])
    }

    @Test("empty code still has one numberable line")
    func emptyCode() {
        #expect(CodeSheetLayout.lines(of: "") == [""])
    }

    @Test("the number column grows by whole digits")
    func numberColumnWidth() {
        #expect(abs(CodeSheetLayout.numberColumnWidth(lineCount: 9) - 6.6) < 0.0001)
        #expect(abs(CodeSheetLayout.numberColumnWidth(lineCount: 10) - 13.2) < 0.0001)
        #expect(abs(CodeSheetLayout.numberColumnWidth(lineCount: 100) - 19.8) < 0.0001)
        #expect(abs(CodeSheetLayout.numberColumnWidth(lineCount: 1000) - 26.4) < 0.0001)
    }

    @Test("the gutter keeps the number frame at 22 pt and the code origin at 38 pt")
    func gutterRightEdge() {
        // The captured *ink* positions are 21 (number right) and 39.3 (code
        // left); the 1 pt / 1.3 pt offsets are the JBM glyph bearings.
        for count in [1, 9, 10, 99, 100, 999] {
            let gutter = CodeSheetLayout.gutter(lineCount: count)
            #expect(abs(gutter.leading + gutter.width - 22) < 0.0001)
            #expect(abs(gutter.gap - 16) < 0.0001)
            #expect(abs(gutter.leading + gutter.width + gutter.gap - 38) < 0.0001)
        }
    }

    @Test("four-digit files clamp the leading at zero")
    func wideGutterClamps() {
        let gutter = CodeSheetLayout.gutter(lineCount: 1000)
        #expect(gutter.leading == 0)
    }
}
