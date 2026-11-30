import SwiftUI
import UIKit

/// The Markdown format bar that floats above the keyboard while a note is
/// being edited.
///
/// It is a capsule, not a full-width bottom bar, and it only emits
/// `WikiEditorCommand`: the screen maps each command to a pure
/// `WikiMarkdownEditing` operation against the current draft and selection,
/// so the toolbar never reads or rewrites the text itself.
struct WikiEditorToolbar: View {
    var onCommand: (WikiEditorCommand) -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                button("arrow.uturn.backward", String(localized: "撤销"), .undo)
                button("arrow.uturn.forward", String(localized: "重做"), .redo)
                separator
                headingMenu
                separator
                button("bold", String(localized: "Bold"), .bold)
                button("italic", String(localized: "Italic"), .italic)
                separator
                button("list.bullet", String(localized: "Bulleted list"), .bulletList)
                button("list.number", String(localized: "Numbered list"), .numberedList)
                button("text.quote", String(localized: "Quote"), .quote)
                separator
                button("chevron.left.forwardslash.chevron.right", String(localized: "内联代码"), .inlineCode)
                button("curlybraces.square", String(localized: "Code block"), .codeBlock)
                separator
                linkButton
                button("paperclip", String(localized: "Attachment"), .attachment)
                separator
                button("keyboard.chevron.compact.down", String(localized: "Dismiss keyboard"), .dismissKeyboard)
            }
            .padding(.horizontal, 6)
            .frame(height: 44)
        }
        .frame(height: 44)
        .clipShape(Capsule())
        .background(Capsule().fill(WikiStyle.card(scheme)))
        .overlay(
            Capsule().strokeBorder(
                scheme == .dark ? Color.white.opacity(0.14) : WikiStyle.cardBorder(scheme),
                lineWidth: 1 / UIScreen.main.scale
            )
        )
        .shadow(
            color: .black.opacity(scheme == .dark ? 0.40 : 0.08),
            radius: 10,
            x: 0,
            y: 4
        )
    }

    /// Heading level lives behind one button: three levels would spend a third
    /// of the bar on near-identical keys.
    private var headingMenu: some View {
        Menu {
            Button("H1") { onCommand(.heading(1)) }
            Button("H2") { onCommand(.heading(2)) }
            Button("H3") { onCommand(.heading(3)) }
        } label: {
            HStack(spacing: 2) {
                AppSymbol("textformat", size: 15)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(iconColor)
            .frame(minWidth: 46, minHeight: 40)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(String(localized: "Heading level")))
    }

    private var linkButton: some View {
        Button {
            onCommand(.link)
        } label: {
            Text("[[")
                .font(WikiStyle.mono(13, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 38, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(String(localized: "Wiki link")))
    }

    private func button(
        _ symbol: String,
        _ label: String,
        _ command: WikiEditorCommand
    ) -> some View {
        Button {
            onCommand(command)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 38, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    private var separator: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(width: 0.5, height: 16)
            .padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    private var iconColor: Color {
        WikiStyle.ink(scheme).opacity(0.80)
    }
}
