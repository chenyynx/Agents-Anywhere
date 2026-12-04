import SwiftUI

/// The official end-of-turn "Diff" pill.
///
/// It is deliberately not a timeline row: the chat page hosts it in the
/// composer dock, above the capsule and below the reply's action row, and only
/// for the latest settled turn (`TurnChangesSummary` decides when there is
/// one). The counts are the turn's tool-call contributions, not the whole
/// branch diff the Changes sheet will show.
struct TurnSummaryBand: View {
    /// The row's layout height: the 44 pt hit target plus the 8 pt gap under
    /// the capsule. The chat page reserves exactly this at the transcript's
    /// bottom (`SessionBandTranscriptInset`), so the floating band never
    /// covers the last row when the reader is at the bottom.
    static let rowHeight: CGFloat = 52

    let stat: TurnDiffStat

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var badgeFontSize: CGFloat = 13

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "Diff")
                .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                // Official CodePillLabel uses the primary text ink; text400 is
                // the Code page's secondary grey and made the label look muted.
                .foregroundStyle(.primary)
            if stat.isComplete, stat.hasCounts {
                HStack(spacing: 6) {
                    Text(verbatim: "+\(stat.added)")
                        .foregroundStyle(CodePageTheme.diffIndicatorAddText.resolved(for: colorScheme))
                    Text(verbatim: "−\(stat.removed)")
                        .foregroundStyle(CodePageTheme.diffIndicatorRemoveText.resolved(for: colorScheme))
                }
                .font(.system(size: badgeFontSize, weight: .semibold).monospacedDigit())
            }
        }
        // Official CodePillLabel: 6 pt vertical padding around a 21 pt line
        // box → a 33 pt capsule, in the shared `PillChrome` (fill, 1 px
        // hairline, shadow) that the bottom toast wears too.
        .pillChrome()
        // The overlay wrapper supplies the width; the capsule itself stays
        // intrinsic so it can never poison the composer's layout proposal.
        // The visual capsule is 33 pt; the row carries the official 44 pt
        // hit target, now that tapping opens the Changes sheet.
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .padding(.bottom, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if stat.isComplete, stat.hasCounts {
            return "Diff +\(stat.added) −\(stat.removed)"
        }
        return String(localized: "Diff") + "，" + String(localized: "部分变更未计入")
    }
}
