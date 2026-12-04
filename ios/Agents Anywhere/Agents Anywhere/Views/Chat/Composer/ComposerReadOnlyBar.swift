import SwiftUI

/// Stands in for the composer when the session cannot be written from here
/// (notice redesign v1 §⑤): read-only, archived, or driven by another device.
/// It replaces the old floating takeover capsule in `SessionChatView`'s
/// `statusOverlay` (`takeoverPill`, ~1251): 「接管」 runs the same action —
/// the caller passes `{ pendingTakeover = true }`, which opens the existing
/// `SessionTakeoverConfirmation` alert — and is enabled by the same
/// `model.canChangeTakeover`.
///
/// Chrome follows the collapsed composer it replaces (`.glassEffect` in a
/// continuous rounded rect at the composer's own corner radius and height),
/// so swapping it in does not move the timeline's bottom inset. View only; the
/// integration pass wires it into `SessionChatView`.
struct ComposerReadOnlyBar: View {
    let kind: ComposerReplacementKind
    var canTakeOver = false
    var onTakeOver: () -> Void = {}
    /// The collapsed composer's corner radius and height
    /// (`ChatControlMetrics.collapsedCornerRadius` / `.collapsedHeight`).
    var cornerRadius: CGFloat = 24
    var minHeight: CGFloat = 48

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .callout) private var titleSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var detailSize: CGFloat = 13

    var body: some View {
        HStack(spacing: 10) {
            glyph
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                    .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: titleSize,
                                                        weight: CodePageTheme.markdownHeadingWeight)))
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                    .lineLimit(1)
                Text(kind.detail)
                    .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: detailSize, weight: 400)))
                    .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if kind.offersTakeover {
                Button(String(localized: "接管"), action: onTakeOver)
                    .buttonStyle(CodeInlineButtonStyle(size: .small))
                    .disabled(!canTakeOver)
                    .accessibilityIdentifier("chat.session.takeover")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityIdentifier("chat.composer.readOnly")
    }

    private var glyph: some View {
        let name: String
        switch kind {
        case .readOnly: name = "anthropicon.lockShield"
        case .archived: name = "anthropicon.archive"
        // The shipped official hand mark the old takeover capsule drew.
        case .controlledElsewhere: name = "anthropicon-hand"
        }
        return AnthropiconView(name: name, size: .medium)
            .frame(width: 16, height: 16)
            .foregroundStyle(AppTheme.composerRowIcon(colorScheme))
            .frame(width: 20, height: 20)
    }
}

#Preview("Composer read-only bar") {
    VStack(spacing: 12) {
        ComposerReadOnlyBar(kind: .controlledElsewhere, canTakeOver: true)
        ComposerReadOnlyBar(kind: .controlledElsewhere, canTakeOver: false)
        ComposerReadOnlyBar(kind: .archived)
        ComposerReadOnlyBar(kind: .readOnly)
    }
    .padding(16)
}
