import SwiftUI
import UIKit

/// Line-numbered read-only code document.
///
/// One row per logical line, so wrapped continuations keep no number and
/// start at the code column. The monospaced face is resolved through UIFont;
/// `MarkdownFontFactory`'s fallback is the proportional system font, which is
/// wrong for code.
struct CodeDocumentView: View {
    let code: String
    var wrapsLines: Bool
    var showsLineNumbers: Bool
    var ink: Color = ChatPalette.codeSheetInk.color
    var lineNumberInk: Color = ChatPalette.codeSheetLineNumber.color

    var body: some View {
        let lines = CodeSheetLayout.lines(of: code)
        let numbers = showsLineNumbers
        let gutter = CodeSheetLayout.gutter(lineCount: lines.count)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if numbers {
                        Text(String(index + 1))
                            .font(Self.monoFont(11))
                            .foregroundStyle(lineNumberInk)
                            .frame(width: gutter.width, alignment: .trailing)
                            .padding(.leading, gutter.leading)
                            .padding(.trailing, gutter.gap)
                            .accessibilityHidden(true)
                    }

                    codeLine(line)
                        .padding(.leading, numbers ? 0 : CodeSheetLayout.contentLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.trailing, 20)
        .environment(\.layoutDirection, .leftToRight)
        .textSelection(.enabled)
    }

    private func codeLine(_ line: String) -> some View {
        Text(line.isEmpty ? " " : line)
            .font(Self.monoFont(13))
            .foregroundStyle(ink)
            .fixedSize(horizontal: !wrapsLines, vertical: true)
            .frame(maxWidth: wrapsLines ? CGFloat.infinity : nil, alignment: .leading)
            .frame(minHeight: 17.5, alignment: .topLeading)
            .multilineTextAlignment(.leading)
    }

    private static func monoFont(_ size: CGFloat) -> Font {
        if let font = UIFont(name: "JetBrainsMono-Regular", size: size) {
            return Font(font)
        }
        return Font(UIFont.monospacedSystemFont(ofSize: size, weight: .regular))
    }
}
