import SwiftUI

/// The official interrupted-response notice (ClaudeChatUI.InterruptedResponseBanner).
///
/// Decompiled shape (26110919 Claude.app): `ChatMessageBanner` — one
/// `RoundedRectangle`-bordered line, a leading info glyph and the
/// sentence 「<Agent> 的回复已中断。」. The official variant also
/// carries an optional Retry capsule; pp 2026-11-14 chose the notice-only
/// variant until the runtime gains a regenerate path. Notice redesign v1
/// (2026-12-05) wires the capsule at every current call site; its action is
/// the redesign's explicit re-read (`session.refresh()`), never a replay of
/// the stopped turn. A caller without a retry still gets the one-line card.
///
/// Metrics are measured from the official screenshot (@3x, 393pt wide) and
/// cross-checked against the design-system constants:
/// - card width = content width (16pt page margins);
/// - height 40.3pt = 10pt vertical padding + a 20.8pt line box;
/// - 12pt horizontal padding, 20pt icon slot + 8pt gap;
/// - 13pt text, the info glyph drawn at 16pt (the official 4px ring at @3x);
/// - #52514E ink (`AppTheme.composerRowIcon`), ~10% black hairline, 12pt
///   continuous corners;
/// - light: border only on the page; dark: the `bg000` tile fill #20201F
///   (`AppTheme.composerTileBackground`) under the hairline.
struct ChatInterruptedNoticeCard: View {
    /// The session's configured agent name ("Claude", "Codex", …). The
    /// official copy names the agent; AA must not hardcode Claude for
    /// non-Claude runtimes (pp 2026-11-14).
    let agentName: String
    /// The trailing 「重试」 capsule's action. Nil draws no capsule.
    var onRetry: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// The card's height before it is measured. Used by the collection's
    /// pre-measure estimate; the row is measured for real once hosted.
    ///
    /// The inner row is the taller of the notice text's 20.8 pt line box and
    /// the trailing 「重试」 capsule: `CodeInlineButtonStyle(.small)` frames
    /// its label at the scaled 21 pt line height plus 6 pt vertical padding
    /// and caps its Dynamic Type at xxxLarge. The old flat 41 assumed the
    /// text alone, so every drawn card with the capsule was 9 pt taller than
    /// the estimate at small text sizes — a step group carrying the card
    /// corrected by exactly +9 on every open (b2057 device 2026-12-06:
    /// estimate 95, drawn 104, `timeline.row.overflow` then a `rowMeasured`
    /// settle of +9.00 after each landing).
    static func estimatedHeight(traits: UITraitCollection?) -> CGFloat {
        let metrics = UIFontMetrics(forTextStyle: .callout)
        let scaled = metrics.scaledValue(for: 21, compatibleWith: traits)
        // The button caps its own scaling; mirror the cap so a huge system
        // size does not over-reserve.
        let capped = metrics.scaledValue(
            for: 21,
            compatibleWith: UITraitCollection(
                preferredContentSizeCategory: .extraExtraExtraLarge))
        let capsule = min(scaled, capped) + 12
        return ceil(max(20.8, capsule)) + 20
    }

    var body: some View {
        HStack(spacing: 8) {
            AnthropiconView(name: "anthropicon.info", size: .small)
                .frame(width: 16, height: 16)
                .frame(width: 20, height: 20)

            Text("\(agentName) 的回复已中断。")
                .font(.custom(CodePageTheme.sansFontName,
                              size: 13,
                              relativeTo: .caption))
                .frame(minHeight: 20.8, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            if let onRetry {
                NoticeRetryButton(action: onRetry)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .foregroundStyle(AppTheme.composerRowIcon(colorScheme))
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(fill)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Self.border(colorScheme), lineWidth: 1 / displayScale)
            }
        }
        // The collection column already carries the official 16pt page inset
        // (CodeMessageRowView relies on the same column margin), so the card
        // spans it exactly like the official capture.
        // `.combine` folds a Button into the summary and VoiceOver can no
        // longer reach it; with a Retry capsule keep the children (`.contain`)
        // so 「重试」 stays its own element.
        .accessibilityElement(children: onRetry == nil ? .combine : .contain)
    }

    /// Light mode keeps the official border-only card on the page
    /// (`#F9F9F7`); dark mode lays the `bg000` tile fill #20201F under it.
    private var fill: Color {
        colorScheme == .dark ? AppTheme.composerTileBackground(colorScheme) : .clear
    }

    /// The notice cards' hairline: 10% black light / 14% white dark. Shared
    /// with `ChatDangerNoticeCard` so the two cards keep one geometry.
    static func border(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
    }
}

/// The 「↻ 重试」 capsule inside a notice card: the official inline capsule
/// (`CodeInlineButtonStyle`, small) with the `inlineButtonDarkTint` lift in
/// dark mode, so it reads on the card fill the way the official one does.
struct NoticeRetryButton: View {
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                AnthropiconView(name: "anthropicon.arrowClockwise", size: .small)
                    .frame(width: 14, height: 14)
                Text("重试")
            }
        }
        .buttonStyle(CodeInlineButtonStyle(size: .small))
        .background(Capsule(style: .continuous).fill(AppTheme.inlineButtonDarkTint(colorScheme)))
        .accessibilityLabel(Text("重试"))
    }
}

#Preview("Interrupted notice") {
    VStack(spacing: 12) {
        ChatInterruptedNoticeCard(agentName: "Claude")
        ChatInterruptedNoticeCard(agentName: "Claude", onRetry: {})
    }
    .padding(16)
}
