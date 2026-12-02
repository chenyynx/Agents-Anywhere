import SwiftUI
import UIKit

/// The shared visual-token outlet for the Code page.
///
/// Every visual constant that more than one Code view must agree on lives
/// here, so the official reference (Claude iOS 1.261005.20) has exactly one
/// place to compare against and one place to correct. Geometry private to a
/// single component (for example `WorkingMarkRenderer`'s frame slicing) stays
/// with that component instead.
///
/// Evidence tags follow `docs/perf-6b-c5-code-profile-task.md` §0:
/// - `[E]` read from the official binary / CANONICAL reports.
/// - `[I]` inferred from a screenshot; the source file is cited on each token.
/// - `[U]` not closed statically; the sampled stand-in is labelled as such.
///
/// Font sizes and corner radii are base values under Dynamic Type: views
/// scale them where the official app does. Layout constants (margins,
/// spacing, padding) are fixed points and do not scale.
nonisolated enum CodePageTheme {

    // MARK: - Colour pair

    /// A colour the official UI defines separately per appearance.
    nonisolated struct SchemeColor: Sendable {
        let light: Color
        let dark: Color

        /// Call with the view's `@Environment(\.colorScheme)` value.
        func resolved(for scheme: ColorScheme) -> Color {
            scheme == .dark ? dark : light
        }
    }

    /// UIKit twin of `SchemeColor` for TextKit attribute strings.
    static func uiColor(_ color: SchemeColor) -> UIColor {
        UIColor { traits in
            UIColor(color.resolved(for: traits.userInterfaceStyle == .dark
                                   ? .dark : .light))
        }
    }

    // MARK: - Collapsed tool row

    /// [E] R28 §1.2/§2.1 — the collapsed row's sans text is 15 pt.
    static let toolRowFontSize: CGFloat = 15

    /// [E] R28 §2.2 — the summary target run is `JetBrainsMono-Regular`
    /// 15.0 / 400.0 / 24.0; the 24 pt is its unscaled line height.
    static let toolRowLineHeight: CGFloat = 24

    /// [E] R28 §2.1 — row text weight 400.
    static let toolRowFontWeight: Font.Weight = .regular

    /// [E] R28 §2.1 — the row's sans text is `relative(15.0, .body)`.
    /// Kept apart from `toolRowTextStyle`, which stays the mono/aux
    /// `.footnote` base the official monospaced preset uses.
    static let toolRowBodyTextStyle: Font.TextStyle = .body

    /// [E] R28 §2.1 — the row text's unscaled line height is 21.0; the line
    /// box is pinned to this value so a pure-text row is 21 + 12 = 33 pt.
    static let toolRowTextLineHeight: CGFloat = 21

    /// [E] R28 §2.2/U-B.2 — the official 15 pt monospaced preset and the
    /// DiffIndicator's 11 pt aux preset are built on the footnote text style.
    static let toolRowTextStyle: Font.TextStyle = .footnote

    /// [E] R28 §1.2 — the leading `IconFrame` regular slot is 24 x 24 pt.
    static let toolRowIconFrameSize: CGFloat = 24

    /// [E] R28 U-B.1 / §U 收口三 — the caret is the `anthropicon.caretRight`
    /// descriptor (`0x100bbfb60`) at `Icon.Size.medium` (`w0 = 1`), i.e. a
    /// **20 x 20 pt icon box** with the artwork aspect-fitted inside it. The
    /// outer frame is `.frame(height: 24)` (`0x101e3eaa0`), no rotation.
    static let toolRowCaretSlotSize: CGFloat = 20
    static let toolRowCaretFrameHeight: CGFloat = 24

    /// The official fonts, bundled from the official IPA's
    /// `ClaudeFonts_ClaudeFonts.bundle` (registered by `AppFontRegistry`).
    static let sansFontName = "AnthropicSansMobileVariable-TextRegular"
    static let serifFontName = "AnthropicSerifMobileVariable-TextRegular"
    static let monoFontName = "JetBrainsMono-Regular"

    /// [E] R28 §1.2 — `CollapsedStepsRow` outer padding is
    /// `.padding(.vertical, 6)`, no horizontal padding and no `minHeight`.
    /// The 8 pt all-sides value belongs to `ToolCallRowContent` (welcome /
    /// expanded card), a different component.
    static let toolRowButtonPadding: CGFloat = 6

    /// [E] R28 §3/U-B.3 — the official `text400` token, sRGB alpha 1.0:
    /// light `(0.482, 0.475, 0.455)`, dark `(0.592, 0.584, 0.553)`.
    /// Used by the row's plain text and its caret.
    static let text400Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.482, green: 0.475, blue: 0.455),
        dark: Color(.sRGB, red: 0.592, green: 0.584, blue: 0.553))

    /// [E] R28 §3 — the official `text500` token. In 1023 it shares
    /// `text400`'s light/dark RGB pair; only the token name differs. Used by
    /// the leading `IconFrame`.
    static let text500Color: SchemeColor = text400Color

    /// [E] R28 §2.3 — the summary target run's `text100` token:
    /// light `(0.075, 0.075, 0.075)`, dark `(0.976, 0.976, 0.969)`.
    static let text100Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.075, green: 0.075, blue: 0.075),
        dark: Color(.sRGB, red: 0.976, green: 0.976, blue: 0.969))

    /// [E] R28 §2.3 — the summary's non-target runs (verb / category phrase /
    /// separator) use `text300`: light `(0.22, 0.22, 0.208)`, dark
    /// `(0.765, 0.761, 0.718)`.
    static let text300Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.22, green: 0.22, blue: 0.208),
        dark: Color(.sRGB, red: 0.765, green: 0.761, blue: 0.718))

    /// [E] R-T4 — the official `border300` token used by the inline capsule
    /// button (`ClaudeInlineButtonStyle`): light `#1E1E1D` at 15%, dark
    /// `#E1E0D9` at 15%. A separate token from the 30% card hairline; the
    /// button stroke is two device pixels of this colour.
    static let border300Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.118, green: 0.118, blue: 0.114, opacity: 0.15),
        dark: Color(.sRGB, red: 0.882, green: 0.878, blue: 0.851, opacity: 0.15))

    /// [E] R28 §2.3 — the summary's failure run `danger00` token:
    /// light `(0.557, 0.149, 0.149)`, dark `(0.957, 0.671, 0.671)`.
    /// (`FailureGlyph`'s own foreground is UNKNOWN after §U 收口二 二-B.3;
    /// do not reuse this token for the glyph.)
    static let danger00Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.557, green: 0.149, blue: 0.149),
        dark: Color(.sRGB, red: 0.957, green: 0.671, blue: 0.671))

    /// [E] R28 §U 收口二 二-B.4 — the status glyph's `accentSecondary100`
    /// token. R1 names the token; the light/dark RGB pair is read from its
    /// two provider functions (`0x100b4c270` light / `0x100b4cbb0` dark),
    /// which load the sRGB doubles and call the generic sRGB helper
    /// `0x100b3a2e0`: light `(0.145, 0.416, 0.749)`, dark
    /// `(0.333, 0.596, 0.906)`, alpha 1.0.
    static let accentSecondary100Color: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.145, green: 0.416, blue: 0.749),
        dark: Color(.sRGB, red: 0.333, green: 0.596, blue: 0.906))

    /// Kept under its old name because other Code chrome (the turn action
    /// bar) reads it as the secondary ink; its value stays `text400`.
    static let toolRowSecondaryColor: SchemeColor = text400Color

    /// The collapsed row's failure ink is the official `danger00` token
    /// (R28 §2.3/U-B.3).
    static let toolRowFailureColor: SchemeColor = danger00Color

    /// Spacing inside a status/tool row. Kept separate from the button
    /// padding: the official evidence fixes the 8 pt padding, not the gap
    /// between the row's glyph and its label.
    static let toolRowSpacing: CGFloat = 6

    /// [E] R-F C5/C7 — the group-detail row's chevron ink is the semantic
    /// token `textMuted` (`0x100b4ac5c` getter → storage `0x108151c40`;
    /// palette name `gray400` at `0x108153040`). Both appearance slots are
    /// written from the same Color (`0x100b36c80`/`0x100b3a388` both read
    /// `0x108153040`), so light = dark = sRGB (0.537, 0.529, 0.506), alpha
    /// 1.0. Do not use this for the collapsed row's caret: that one is
    /// `text400` (`0x100b50c28`, see `text400Color`).
    static let textMutedColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.537, green: 0.529, blue: 0.506),
        dark: Color(.sRGB, red: 0.537, green: 0.529, blue: 0.506))

    // MARK: - Timeline status glyph (`FailureGlyph`)

    /// [E] R-A E3/E4 — failed and partial share one `anthropicon.warning`
    /// icon: `0x100bc75a4` writes `symbolName = "anthropicon.warning"` and the
    /// asset exists in `ClaudeDesignSystem_ClaudeIcons.bundle/Assets.car`.
    /// Only the ink (and the a11y key) differs between the two extents.
    static let failureGlyphAssetName = "anthropicon.warning"

    /// [E] R-S §1 — `TimelineStatusGlyph.body` forces the size byte to 0 when
    /// it builds `FailureGlyph` (`0x101e8e660 strb wzr,[x19,#1]`), i.e.
    /// `Icon.Size.small`; the frame is therefore `16 + 4 × 0 = 16 x 16`.
    static let failureGlyphSize: AnthropiconSize = .small

    /// [E] R-S §4 — the non-failure status icon for `failed` is
    /// `anthropicon.warning` (`0x100bc75a4`), the same artwork as
    /// `FailureGlyph`; waiting/interrupted/denied use `clock`/`stopCircle`.
    static let statusWarningIconName = "anthropicon.warning"

    /// [E] R-A E5 — square frame side `16 + 4 × Icon.Size.raw`
    /// (`0x100d8e6c8` loads 16.0, `0x100d8e6cc` adds `size << 50`;
    /// `_FrameLayout` gets width = height, `.center`). The official size
    /// table is raw 0...4 = 16/20/24/28/32 pt; `rawSize` keeps all five
    /// values assertable even though AA's `AnthropiconSize` stops at 2.
    static func failureGlyphFrameSide(rawSize: Int) -> CGFloat {
        16 + 4 * CGFloat(rawSize)
    }

    static func failureGlyphFrameSide(for size: AnthropiconSize) -> CGFloat {
        failureGlyphFrameSide(rawSize: size.rawValue)
    }

    /// [E] R-A E6/E7/E8 — failed ink as `Color(.sRGB, ...)`, opacity 1.0,
    /// dynamic per appearance: light (0.557, 0.149, 0.149), dark
    /// (0.925, 0.494, 0.494). The named token is U (R-A §10); these are the
    /// resolver components, deliberately not `danger00Color` (whose dark
    /// value differs).
    static let failureGlyphFailedColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.557, green: 0.149, blue: 0.149),
        dark: Color(.sRGB, red: 0.925, green: 0.494, blue: 0.494))

    /// [E] R-A E6/E7 — partial ink as `Color(.sRGB, ...)`, opacity 1.0:
    /// light (0.451, 0.271, 0.000), dark (0.859, 0.576, 0.000).
    static let failureGlyphPartialColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.451, green: 0.271, blue: 0),
        dark: Color(.sRGB, red: 0.859, green: 0.576, blue: 0))

    // MARK: - Group detail list

    /// [E] R-D §2 — `PlainListRowInsets` gets
    /// `EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24)`
    /// (`0x100fd64d0`: `0x105a68200` = 0.0 and `0x105a68238` = 24.0, stored
    /// as top/leading/bottom/trailing). The page therefore adds no extra
    /// horizontal padding of its own.
    static let groupListRowInsets = EdgeInsets(top: 0, leading: 24,
                                               bottom: 0, trailing: 24)

    /// [E] R-E C3 — `TimelineConnector` line width 2.0 pt
    /// (`0x100fd7610` → `_FrameLayout.init` at `0x100fd7620`).
    static let timelineConnectorWidth: CGFloat = 2

    /// [E] R-P Q2 — the inter-row connector is a **Capsule 2 × 16 pt**
    /// (`_FrameLayout(2, 16)` at `0x100fd7900`/`0x100fd7910`, constants
    /// `0x4000000000000000` / `0x4030000000000000`), centred in the 24 pt
    /// column, then leading-aligned in the cell. This is the visible line
    /// between rows; the row-internal overlay line is a different shape
    /// (Rectangle) with a height that collapses to 0 on single-line rows.
    static let timelineConnectorHeight: CGFloat = 16

    /// [E] R-E C3 — the connector's column is 24.0 pt wide
    /// (`0x100fd767c` → `_FrameLayout.init`), and the 2 pt line is centered
    /// inside it; the column is the only horizontal positioning parameter
    /// (R-E C4: no offset constant).
    static let timelineConnectorColumnWidth: CGFloat = 24

    /// [E] R-E C5 — dynamic connector ink: light = sRGB
    /// (0.043, 0.043, 0.043) at opacity 0.1, dark = white at opacity 0.1
    /// (`0x100b4aa2c` → init `0x100b41cc4`; light `0x1081526d0`, dark
    /// `0x1081526d8`). The token name and the Shape type are U (R-E §未解).
    static let timelineConnectorColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.043, green: 0.043, blue: 0.043, opacity: 0.1),
        dark: Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0.1))

    // MARK: - Diff indicator (+N / −N)

    /// [E] CANONICAL/04-tool-calls.md §6.2 — 4.5 pt; a `ScaledMetric` in the
    /// official app, so views should scale it with Dynamic Type.
    static let diffIndicatorCornerRadius: CGFloat = 4.5

    /// [E] R28 U-B.2 — 11 pt / weight 550 / lineHeight 16, relative to
    /// `.footnote` (`0x100b6c300`/`0x100b6c3d0`/`0x100b6c424`).
    static let diffIndicatorFontSize: CGFloat = 11
    static let diffIndicatorFontWeight: CGFloat = 550
    static let diffIndicatorLineHeight: CGFloat = 16

    /// [E] R19 `tool-row-status.md` — horizontal padding 6 (ScaledMetric).
    static let diffIndicatorHorizontalPadding: CGFloat = 6

    /// [E] R19 `tool-row-status.md` — each half is 18 pt tall (ScaledMetric).
    static let diffIndicatorHeight: CGFloat = 18

    /// [E] R28 U-B.2 — add ink light
    /// `(0.118, 0.620, 0.235)` / dark `(0.196, 0.843, 0.294)`, sRGB; the fill
    /// is the same colour at alpha 0.2.
    static let diffIndicatorAddText: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.118, green: 0.620, blue: 0.235),
        dark: Color(.sRGB, red: 0.196, green: 0.843, blue: 0.294))

    static let diffIndicatorAddFill: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.118, green: 0.620, blue: 0.235, opacity: 0.2),
        dark: Color(.sRGB, red: 0.196, green: 0.843, blue: 0.294, opacity: 0.2))

    /// [E] R28 U-B.2 — remove ink light
    /// `(0.804, 0.125, 0.329)` / dark `(1.000, 0.173, 0.337)`, sRGB; the fill
    /// is the same colour at alpha 0.2.
    static let diffIndicatorRemoveText: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.804, green: 0.125, blue: 0.329),
        dark: Color(.sRGB, red: 1.000, green: 0.173, blue: 0.337))

    static let diffIndicatorRemoveFill: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.804, green: 0.125, blue: 0.329, opacity: 0.2),
        dark: Color(.sRGB, red: 1.000, green: 0.173, blue: 0.337, opacity: 0.2))

    // MARK: - Diff lines

    /// [E] CANONICAL/04-tool-calls.md §5.2 `DiffView` — added line: light
    /// (0, 0.576, 0), dark (0.047, 0.639, 0.047). The colour paints the 2 pt
    /// leading bar of a diff row, not the row background.
    static let diffLineAdd: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0, green: 0.576, blue: 0),
        dark: Color(.sRGB, red: 0.047, green: 0.639, blue: 0.047))

    /// [E] CANONICAL/04-tool-calls.md §5.2 `DiffView` — removed line: light
    /// (0.816, 0.231, 0.231), dark (0.89, 0.286, 0.282). The colour paints the
    /// 2 pt leading bar of a diff row, not the row background.
    static let diffLineRemove: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.816, green: 0.231, blue: 0.231),
        dark: Color(.sRGB, red: 0.89, green: 0.286, blue: 0.282))

    // MARK: - Timeline layout

    /// Extra trailing inset for a user row. The hosting cell's width ends at
    /// the 16 pt content margin, so a 140 pt card flush to that edge has its
    /// right-side shadow clipped. Four points give the 2 pt-radius shadow its
    /// full blur inside the cell, like the official card's outer edge.
    static let userRowShadowInset: CGFloat = 4

    /// [E] CANONICAL/05-layout-scroll.md §3.3 — `SessionMessageStyle` default.
    static let interMessageSpacing: CGFloat = 10

    /// [E] CANONICAL/05-layout-scroll.md §3.1 — `rowMargins` is
    /// `(V/2, 16, V/2, 16)` with `V = groupedMessageSpacing ?? interMessageSpacing`,
    /// so the default top side is `interMessageSpacing / 2`.
    static var rowMarginTop: CGFloat { interMessageSpacing / 2 }

    /// [E] CANONICAL/05-layout-scroll.md §3.1 — horizontal margin 16 pt, a
    /// constant-pool value rather than a message-spacing ratio.
    static let rowMarginLeading: CGFloat = 16

    /// [E] CANONICAL/05-layout-scroll.md §3.1 — `V/2`, see `rowMarginTop`.
    static var rowMarginBottom: CGFloat { interMessageSpacing / 2 }

    /// [E] CANONICAL/05-layout-scroll.md §3.1 — horizontal margin 16 pt.
    static let rowMarginTrailing: CGFloat = 16

    /// [E] CANONICAL/05-layout-scroll.md §3.1 — the four sides above, bundled
    /// for the row modifier.
    static var rowMargins: EdgeInsets {
        EdgeInsets(top: rowMarginTop,
                   leading: rowMarginLeading,
                   bottom: rowMarginBottom,
                   trailing: rowMarginTrailing)
    }

    /// [E] CANONICAL/05-layout-scroll.md §3.3 — per-segment vertical padding
    /// (`SessionMessageStyle.segmentVerticalPadding`). Official consumes it
    /// only for a few tool segment kinds (writingDraft / threadSessionCard /
    /// artifactCard / brief / workflow; EVIDENCE/round19/bubble-layout.md:89),
    /// never around a message's text or collapsed-tool blocks.
    static let segmentVerticalPadding: CGFloat = 4

    /// [E] CANONICAL/05-layout-scroll.md §3.4 — Markdown block spacing inside
    /// one rich document (paragraphs / code blocks / tables). It is not the
    /// gap between a message's blocks (EVIDENCE/round19/bubble-layout.md:85).
    static let blockSpacing: CGFloat = 16

    /// The gap between one message's blocks. Official's `TranscriptBlockStack`
    /// passes `style.interBlockSpacing`, which is nil, so SwiftUI picks its
    /// default (`VStack(alignment:.leading, spacing: nil)`, `0x10295b230`;
    /// EVIDENCE/round19/bubble-layout.md:84). The numeric default is blocked
    /// in the ledger, and CANONICAL/05-layout-scroll.md §3.3 asks the client
    /// for an explicit design value instead of relying on it, so this is the
    /// 8 pt SwiftUI default stack spacing.
    static let blockGap: CGFloat = 8

    // MARK: - Markdown text (official Code page)

    /// [E] CANONICAL/06-visuals-assets.md §1.3 — `Typography.regular`:
    /// 17.0 pt, weight 400, unscaled line height 27.2 (`0x1009f5054`,
    /// `0x1009f5168`).
    static let markdownBodySize: CGFloat = 17
    static let markdownLineHeight: CGFloat = 27.2

    /// The bundled faces; the metrics below come from the real face, not from
    /// the system fallback. Anthropic Sans at 17 pt has a 21.25 pt line
    /// height (the system face is 20.29), so the official line spacing is
    /// 27.2 − 21.25 = 5.95.
    static var markdownBodyFont: UIFont {
        MarkdownFontFactory.font(name: sansFontName,
                                 size: markdownBodySize, weight: 400)
    }
    static var markdownMonoFont: UIFont {
        MarkdownFontFactory.font(name: monoFontName,
                                 size: markdownCodeBlockSize, weight: 400)
    }

    /// [E] `ApplyTypography` sets line spacing to
    /// `unscaledLineHeight − the font's natural line height`
    /// (`CANONICAL/06-visuals-assets.md §1.4`), not the line height itself.
    static var markdownLineSpacing: CGFloat {
        max(0, markdownLineHeight - markdownBodyFont.lineHeight)
    }

    /// [E] CANONICAL/06-visuals-assets.md §1.5 — paragraph spacing =
    /// `fontSize × 1.0`.
    static var markdownParagraphSpacing: CGFloat { markdownBodySize }

    /// [E] R19 `typography-inline.md` §3 (correcting the old 13 pt
    /// INFERENCE) — inline code is `Typography.monospaced`: 15.0 / 24.0 /
    /// 400 / `.footnote` (`0x1009f6504`, `0x1009f661c`). 13 pt is the code
    /// card *title* (monoAux), a different role.
    static let markdownInlineCodeSize: CGFloat = 15
    /// [E] R19 `typography-inline.md` §7 — the monospaced preset's unscaled
    /// line height, scaled with `.footnote`.
    static let markdownInlineCodeLineHeight: CGFloat = 24

    /// [E] §1.3 — `monospaced` 15.0 / 24.0 (`0x1009f6504`, `0x1009f661c`);
    /// the Code card and tool rows share this preset.
    static let markdownCodeBlockSize: CGFloat = 15
    static let markdownCodeBlockLineHeight: CGFloat = 24
    /// JetBrains Mono at 15 pt has a 19.8 pt line height (the system mono is
    /// 17.9), so the official 24 pt code line height gives 4.2 pt of leading.
    static var markdownCodeBlockLineSpacing: CGFloat {
        max(0, markdownCodeBlockLineHeight - markdownMonoFont.lineHeight)
    }

    /// [E] R19 `typography-inline.md` §1 — H1 24 / H2 20 / H3–H6 17, all
    /// `.relative`. The heading presets are `HeadingStyles.level1/level2/
    /// default` (`level1` `0x1009f4460`, `level2` `0x1009f4968`, default =
    /// bold `0x1009f53a4`).
    static let markdownHeadings: [CGFloat] = [24, 20, 17]
    /// [E] R19 `typography-inline.md` §1.2 — unscaled line heights 31.2 /
    /// 26.0 / 27.2, each scaled with its own text style.
    static let markdownHeadingLineHeights: [CGFloat] = [31.2, 26, 27.2]
    /// [E] R19 `typography-inline.md` §1.2 — heading weight 550 for every
    /// level (`0x4081300000000000`).
    static let markdownHeadingWeight: CGFloat = 550
    /// [E] R19 `typography-inline.md` §1.2 — paragraph spacing multipliers:
    /// before = 0.4 (default theme), after = 0.6 (Code theme override).
    static let markdownHeadingTopSpacingMultiplier: CGFloat = 0.4
    static let markdownHeadingBottomSpacingMultiplier: CGFloat = 0.6
    /// [E] R19 `typography-inline.md` §6 — Code theme `indentSize = 24.0`.
    static let markdownListIndent: CGFloat = 24

    /// The Code page's Markdown scale: the official regular/mono presets and
    /// spacing multipliers. The reader's compact Chat scheme does not apply
    /// to the Code page.
    static var markdownScale: ChatTypeScale { ChatTypeScale(
        body: markdownBodySize,
        lineSpacing: markdownLineSpacing,
        paragraphSpacing: markdownParagraphSpacing,
        headings: markdownHeadings,
        inlineCodeRatio: markdownInlineCodeSize / markdownBodySize,
        codeBlockRatio: markdownCodeBlockSize / markdownBodySize,
        codeBlockLineSpacingRatio: markdownCodeBlockLineSpacing / markdownCodeBlockSize,
        inlineCodePin: markdownInlineCodeSize,
        codeBlockPin: markdownCodeBlockSize)
    }

    /// The thinking detail sheet keeps the **15 / 400 / 21** preset by
    /// product decision (2026-10-29).
    ///
    /// The decompiled evidence points the other way: `MarkdownTextRenderer`
    /// (`init 0x101b0a1b8`, Fonts builder `0x101b0a588`) takes its prose
    /// fonts from `theme.regularStyle`, whose default is
    /// **17.0 / 400 / 27.2** — the same preset the Code message body uses.
    /// The 15/21 values come from the global Typography (`0x100b6a998`),
    /// which is not in that renderer's font pipeline. The current value is
    /// therefore a deliberate deviation, recorded here so a later evidence
    /// pass does not silently "fix" it back.
    ///
    /// U for this surface: paragraph spacing, heading sizes and the
    /// inline-code/code-block presets reuse the Code page ratios.
    static var toolRowSansFont: UIFont {
        MarkdownFontFactory.font(name: sansFontName,
                                 size: toolRowFontSize, weight: 400)
    }
    static var thinkingMarkdownScale: ChatTypeScale { ChatTypeScale(
        body: toolRowFontSize,
        lineSpacing: max(0, toolRowTextLineHeight - toolRowSansFont.lineHeight),
        paragraphSpacing: toolRowFontSize,
        headings: markdownHeadings,
        inlineCodeRatio: markdownInlineCodeSize / markdownBodySize,
        codeBlockRatio: markdownCodeBlockSize / markdownBodySize,
        codeBlockLineSpacingRatio: markdownCodeBlockLineSpacing / markdownCodeBlockSize,
        inlineCodePin: markdownInlineCodeSize,
        codeBlockPin: markdownCodeBlockSize)
    }

    // MARK: - Code card (official Code page)

    /// [E] R19 `chrome-composer.md` §4 — the Code session page background is
    /// `#F9F9F7` light / `#151515` dark (`CodeSessionContent.body
    /// 0x102a68610`, `.background(Color, ignoresSafeAreaEdges: .all)`).
    static let pageBackgroundColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.976, green: 0.976, blue: 0.969),
        dark: Color(.sRGB, red: 0.082, green: 0.082, blue: 0.082))

    static let pageBackgroundUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.082, green: 0.082, blue: 0.082, alpha: 1)
            : UIColor(red: 0.976, green: 0.976, blue: 0.969, alpha: 1)
    }

    /// [E] CANONICAL/06-visuals-assets.md §2.2 — Markdown text
    /// `#131313` / `#F9F9F7` (`0.075` / `0.976,0.976,0.969`).
    static let markdownTextUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.976, green: 0.976, blue: 0.969, alpha: 1)
            : UIColor(red: 0.075, green: 0.075, blue: 0.075, alpha: 1)
    }

    /// Selection tint for transcript text. The system paints the highlight as
    /// this colour at ~20%; the official transcript's grey reads 210 over the
    /// 249 page (pp 2026-11-21 screenshots), which is a #363636 tint at that
    /// alpha — a black tint read 199. Dark mode keeps a light tint so the
    /// highlight stays visible on the dark page.
    static let selectionTintUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 1)
            : UIColor(white: 54.0 / 255.0, alpha: 1)
    }

    /// The Code page's three link/code inks are user-tunable (pp 2026-11-22).
    /// Each resolves its stored pair at draw time, so a settings change shows
    /// up the next time the page draws without rebuilding any document. The
    /// built-in pairs keep the shipped values — inline code `#184F95` light /
    /// `#6DA7EC` dark (`[E] CANONICAL/06-visuals-assets.md §2.2`).
    static let inlineCodeTextUIColor = codeInkUIColor(.inlineCode)

    /// Every tappable link — file reference or web address — shares one ink
    /// and the official underline (pp 2026-11-22): one affordance, one look.
    /// What a tap opens (in-app preview vs the browser) is the only
    /// difference.
    static let linkTextUIColor = codeInkUIColor(.link)

    private enum CodeInk { case link, inlineCode }

    private static func codeInkUIColor(_ ink: CodeInk) -> UIColor {
        UIColor { traits in
            let colors: ChatColorSettings.Pair
            switch ink {
            case .link: colors = ChatColorSettings.codeLink()
            case .inlineCode: colors = ChatColorSettings.codeInlineCode()
            }
            let hex = traits.userInterfaceStyle == .dark ? colors.dark : colors.light
            guard let (r, g, b) = ChatColorSettings.parse(hex) else { return .label }
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255,
                           blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    /// [E] R19 `typography-inline.md` §3 — inline-code chip fill: grey
    /// 0.043 @5% light, white @7.5% dark.
    static let inlineCodeChipFillUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1, green: 1, blue: 1, alpha: 0.075)
            : UIColor(red: 0.043, green: 0.043, blue: 0.043, alpha: 0.05)
    }

    /// [E] R19 `typography-inline.md` §3 — chip stroke:
    /// `(0.118,0.118,0.114)@15%` light / `(0.882,0.878,0.851)@15%` dark.
    static let inlineCodeChipStrokeUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.882, green: 0.878, blue: 0.851, alpha: 0.15)
            : UIColor(red: 0.118, green: 0.118, blue: 0.114, alpha: 0.15)
    }

    /// [E] R19 `typography-inline.md` §3 — 6.4 pt radius, 4 pt horizontal
    /// padding per side, 1/displayScale stroke.
    static let inlineCodeChipCornerRadius: CGFloat = 6.4
    static let inlineCodeChipHorizontalPadding: CGFloat = 4
    /// UNKNOWN: the official vertical padding has no constant; the chip is
    /// drawn from the font's typographic bounds (`§3`, `§10` #4). 0 is the
    /// minimal symmetric value.
    static let inlineCodeChipVerticalPadding: CGFloat = 0

    /// [E] R19 `typography-inline.md` §5 — table header fill: pure white
    /// light, `(0.102,0.102,0.098)` dark.
    static let tableHeaderFillUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.102, green: 0.102, blue: 0.098, alpha: 1)
            : UIColor(red: 1, green: 1, blue: 1, alpha: 1)
    }

    /// [E] R19 `typography-inline.md` §5 — table border and row lines:
    /// grey 0.043 @10% light, white @10% dark; 1/displayScale wide.
    static let tableBorderUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1, green: 1, blue: 1, alpha: 0.10)
            : UIColor(red: 0.043, green: 0.043, blue: 0.043, alpha: 0.10)
    }

    /// [E] R19 `typography-inline.md` §5 — 12 pt horizontal / 8 pt vertical
    /// cell padding (`0x1042cba20` / `0x1042cba18`).
    static let tableCellPaddingHorizontal: CGFloat = 12
    static let tableCellPaddingVertical: CGFloat = 8

    /// [E] part-ac M2.1 — `blockquoteBarWidth = 2.0`; §2.2 — the bar shares
    /// the text base RGB at 0.15 alpha.
    static let quoteBarWidth: CGFloat = 2
    static let quoteBarUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.882, green: 0.878, blue: 0.851, alpha: 0.15)
            : UIColor(red: 0.118, green: 0.118, blue: 0.114, alpha: 0.15)
    }

    /// [E] §2.3 — card fill `#FFFFFF` light / `#20201F` dark.
    static let codeCardFillUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.125, green: 0.125, blue: 0.122, alpha: 1)
            : UIColor(red: 1, green: 1, blue: 1, alpha: 1)
    }

    /// [E] §2.3 — border/divider `0.118,0.118,0.114` / `0.882,0.878,0.851`
    /// at 0.3 alpha.
    static let codeCardBorderUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.882, green: 0.878, blue: 0.851, alpha: 0.3)
            : UIColor(red: 0.118, green: 0.118, blue: 0.114, alpha: 0.3)
    }

    /// [E] R19 `code-card-highlighting.md` — the title ink is the secondary
    /// grey `#7B7974` light / `#97958D` dark, not the body ink.
    static let codeCardTitleUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.592, green: 0.584, blue: 0.553, alpha: 1)
            : UIColor(red: 0.482, green: 0.475, blue: 0.455, alpha: 1)
    }

    /// [E] R19 `code-card-highlighting.md` — the code body's default ink is
    /// syntax-theme index 0: `#383A42` light / `#ABB2BF` dark.
    static let codeCardTextUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.667, green: 0.698, blue: 0.749, alpha: 1)
            : UIColor(red: 0.220, green: 0.227, blue: 0.259, alpha: 1)
    }

    /// The official highlight.js 11.11.2 theme: nine sRGB colours, one table
    /// for the whole app (`0x104230194` light / `0x1042301b8` dark,
    /// R19 code-card-highlighting.md).
    static let syntaxDefault: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.220, green: 0.227, blue: 0.259),
        dark: Color(.sRGB, red: 0.667, green: 0.698, blue: 0.749))
    static let syntaxComment: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.627, green: 0.631, blue: 0.655),
        dark: Color(.sRGB, red: 0.361, green: 0.388, blue: 0.439))
    static let syntaxKeyword: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.651, green: 0.149, blue: 0.643),
        dark: Color(.sRGB, red: 0.776, green: 0.471, blue: 0.867))
    static let syntaxRed: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.894, green: 0.337, blue: 0.286),
        dark: Color(.sRGB, red: 0.878, green: 0.424, blue: 0.459))
    static let syntaxCyan: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.004, green: 0.518, blue: 0.733),
        dark: Color(.sRGB, red: 0.337, green: 0.714, blue: 0.761))
    static let syntaxGreen: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.314, green: 0.631, blue: 0.310),
        dark: Color(.sRGB, red: 0.596, green: 0.765, blue: 0.475))
    static let syntaxOrange: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.596, green: 0.408, blue: 0.004),
        dark: Color(.sRGB, red: 0.820, green: 0.604, blue: 0.400))
    static let syntaxBlue: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.251, green: 0.471, blue: 0.949),
        dark: Color(.sRGB, red: 0.380, green: 0.682, blue: 0.933))
    static let syntaxYellow: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.757, green: 0.518, blue: 0.004),
        dark: Color(.sRGB, red: 0.902, green: 0.753, blue: 0.482))

    /// [E] EVIDENCE/round19/code-card-highlighting.md:28 — the official header
    /// height is a `ScaledMetric<Double>` over the default `.body` text style
    /// (the relative style is INFERENCE in that evidence). 44 pt is only its
    /// value at the default text size; it has to grow with Dynamic Type or the
    /// scaled title/controls overrun the frame.
    static func codeCardHeaderHeight(category: UIContentSizeCategory) -> CGFloat {
        UIFontMetrics(forTextStyle: .body).scaledValue(
            for: 44,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
    }

    /// [E] §1.3-1.6 and part-ac M4 — 44 pt header at the default text size,
    /// 24 pt continuous radius, 13 pt monoAux title at weight 400.
    static func codeCardStyle(category: UIContentSizeCategory) -> AssistantCodeCardStyle {
        AssistantCodeCardStyle(
            headerHeight: codeCardHeaderHeight(category: category),
            // [E] DATA/tokens.json `codeCard.body.textContainerInset` 16.0
            // (`0x100a501a4` → setTextContainerInset); the header HStack's
            // `.padding(16)` is the same value (`0x100a500d4`).
            contentPadding: 16,
            cornerRadius: 24,
            fillColor: codeCardFillUIColor,
            borderColor: codeCardBorderUIColor,
            titleColor: codeCardTitleUIColor,
            titleFontSize: 13,
            titleWeight: .regular,
            textColor: codeCardTextUIColor,
            // [E] R19 `typography-inline.md` §1.2 / §12 — the target build's
            // heading family is Anthropic Sans (the 2026-03 Serif screenshots
            // predate the family switch), weight 550; headings are not the
            // Serif face any more.
            fonts: MarkdownFontStyle(
                bodyName: sansFontName,
                bodyItalicName: "AnthropicSansMobileVariable-TextRegularItalic",
                headingName: sansFontName,
                headingItalicName: "AnthropicSansMobileVariable-TextRegularItalic",
                monoName: monoFontName,
                bodyWeight: 400,
                boldWeight: 550,
                headingWeight: markdownHeadingWeight),
            quoteBarWidth: quoteBarWidth,
            quoteBarColor: quoteBarUIColor,
            // [E] CANONICAL/05-layout-scroll.md §3.4 — the official Markdown
            // renderer uses one 16 pt block gap (`0x10170a9c8`).
            markdownBlockSpacing: blockSpacing,
            // [E] R19 `typography-inline.md` §3 — the chip painted behind an
            // inline-code run.
            inlineCodeChip: AssistantInlineCodeChipStyle(
                cornerRadius: inlineCodeChipCornerRadius,
                horizontalPadding: inlineCodeChipHorizontalPadding,
                verticalPadding: inlineCodeChipVerticalPadding,
                fillColor: inlineCodeChipFillUIColor,
                strokeColor: inlineCodeChipStrokeUIColor),
            // [E] R19 `typography-inline.md` §5 — 12 / 8 padding, white /
            // #1A1A19 header fill, grey 0.043 @10% / white @10% border.
            tableCellPaddingHorizontal: tableCellPaddingHorizontal,
            tableCellPaddingVertical: tableCellPaddingVertical,
            tableHeaderFillColor: tableHeaderFillUIColor,
            tableBorderColor: tableBorderUIColor)
    }

    /// [E] CANONICAL/05-layout-scroll.md §3.2 — default row bottom padding is
    /// `interMessageSpacing - (groupedMessageSpacing ?? interMessageSpacing)`.
    static let rowBottomPadding: CGFloat = 0

    // MARK: - Working mark

    /// [E] CANONICAL/20-working-mark.md §5 — the mark's fixed 20 x 20 box.
    static let workingMarkSize: CGFloat = 20

    /// [E] CANONICAL/20-working-mark.md §1 — the flipbook runs at 30 fps.
    static let workingMarkFrameRate: Double = 30

    /// [E] CANONICAL/20-working-mark.md §1 — think body, `_in` 16 frames.
    static let workingMarkThinkOpeningFrames: Int = 16

    /// [E] CANONICAL/20-working-mark.md §1 — think body, `_loop` 110 frames.
    static let workingMarkThinkLoopFrames: Int = 110

    /// [E] CANONICAL/20-working-mark.md §1 — think body, `_out` 15 frames.
    static let workingMarkThinkClosingFrames: Int = 15

    /// [E] CANONICAL/20-working-mark.md §1 — 16 / 30 s, about 0.53 s.
    static var workingMarkThinkOpeningDuration: Double {
        Double(workingMarkThinkOpeningFrames) / workingMarkFrameRate
    }

    /// [E] CANONICAL/20-working-mark.md §1 — 110 / 30 s, about 3.67 s.
    static var workingMarkThinkLoopDuration: Double {
        Double(workingMarkThinkLoopFrames) / workingMarkFrameRate
    }

    /// [E] CANONICAL/20-working-mark.md §1 — 15 / 30 s, 0.50 s.
    static var workingMarkThinkClosingDuration: Double {
        Double(workingMarkThinkClosingFrames) / workingMarkFrameRate
    }

    /// [E] CANONICAL/20-working-mark.md §2 — `Spring(duration: 0.5, bounce: 0)`.
    static let workingMarkSpringResponse: Double = 0.5

    /// [E] CANONICAL/20-working-mark.md §2 — bounce 0 (damping 1.0).
    static let workingMarkSpringBounce: Double = 0

    /// [E] CANONICAL/20-working-mark.md §2 — the spring above as a SwiftUI
    /// animation, for glide and the seat's transform-to-identity.
    static var workingMarkSpring: Animation {
        .spring(duration: workingMarkSpringResponse, bounce: workingMarkSpringBounce)
    }

    /// [E] CANONICAL/20-working-mark.md §6 — the exit animation group lasts
    /// 0.4 s.
    static let workingMarkExitDuration: Double = 0.4

    /// [E] CANONICAL/20-working-mark.md §6 — exit shrinks scale to 0.01.
    static let workingMarkExitScale: CGFloat = 0.01

    /// [I] CANONICAL/20-working-mark.md §6 — the exit keyframe values end at
    /// opacity 0 (decoded as `[s8, s8, 0]`; the report marks the values
    /// inference).
    static let workingMarkExitOpacity: Double = 0

    /// [I] `/home/ubuntu/aa-test/working_mark_crop.png` — the three dots'
    /// interiors sample to `#CF7D5D` / `#D2785E` / `#CE775B` after the photo's
    /// JPEG shift. The dark reference
    /// `/home/ubuntu/aa-test/claude-ios-re/REFERENCES/round2/device/code_session_dark_de_1170x2532.png`
    /// carries the exact brand orange `#D97757` in the mark's dot (30 identical
    /// pixels), so both schemes use that value. The official flipbook may bake
    /// colour per frame; this is the tint AA draws with until frame art exists.
    static let workingMarkTint: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.851, green: 0.467, blue: 0.341),
        dark: Color(.sRGB, red: 0.851, green: 0.467, blue: 0.341))

    // MARK: - Running status line (`... Computing...`)

    /// [I] `/home/ubuntu/.agents-anywhere-moonveil/attachments/sess_W6JkIc1Jh6PwbQ/file_Daj1ZqByuk14ZB0x-Photo-9F31958B.jpeg`
    /// (2026-10-22) — the ink box is 44 px = 14.67 pt from cap top to the
    /// 'p'/'g' descender. The 17 pt body in the same capture measures a
    /// 0.745 em ascender, so 14.67 / (0.745 + ~0.21) = 15.3 pt; stored as
    /// 15 pt. Official size is [U].
    static let runningStatusFontSize: CGFloat = 15

    /// [E] R19 `tool-row-status.md` — working status text: light
    /// `(0.322, 0.318, 0.306)`, dark `(0.765, 0.761, 0.718)`.
    static let runningStatusColor: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.322, green: 0.318, blue: 0.306),
        dark: Color(.sRGB, red: 0.765, green: 0.761, blue: 0.718))

    /// [E] R19 `tool-row-status.md` — the working row is
    /// `HStack(spacing: 4)` with the 20×20 mark and the text.
    static let workingStatusSpacing: CGFloat = 4

    /// [E] CANONICAL/20-working-mark.md §4 — the connecting verb list rotates
    /// once a second (`PeriodicTimelineSchedule(by: 1.0)`).
    static let runningStatusVerbRotationInterval: Double = 1.0

    // MARK: - User message bubble

    // [E] EVIDENCE/round18/user-row-and-action-bar.md §1.3–§1.5.

    /// [E] round18 §1.3 — light `#F0EFEC` (0.941, 0.937, 0.925), dark
    /// `#2C2C2A` (0.173, 0.173, 0.165), sRGB dynamic colour.
    static let userBubbleFill: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.941, green: 0.937, blue: 0.925),
        dark: Color(.sRGB, red: 0.173, green: 0.173, blue: 0.165))

    /// [E] round18 §1.3 — the Markdown theme's body ink, `#131313` light /
    /// `#F9F9F7` dark. The bubble does not reuse the app accent.
    static let userBubbleText: SchemeColor = SchemeColor(
        light: Color(.sRGB, red: 0.0745, green: 0.0745, blue: 0.0745),
        dark: Color(.sRGB, red: 0.9765, green: 0.9765, blue: 0.9686))

    /// [E] round18 §1.2 — 24 pt `RoundedRectangle` with the `.continuous`
    /// style; the content shape is a separate height-capped shape and does not
    /// affect the fill.
    static let userBubbleCornerRadius: CGFloat = 24

    /// [E] round18 §1.2 — `.padding(.horizontal, 16)`.
    static let userBubbleHorizontalPadding: CGFloat = 16

    /// [E] round18 §1.2 — `.padding(.vertical, 12)`.
    static let userBubbleVerticalPadding: CGFloat = 12

    /// [E] round18 §1.4 — the opposite-side gutter is 36 pt; a short bubble
    /// right-aligns against the row's trailing margin.
    static let userBubbleLeadingGutter: CGFloat = 36

    /// [E] round18 §1.4 — row inner max width = column − 36 pt gutter.
    /// Kept as a spacing token for stacked pieces.
    static let userBubbleSpacing: CGFloat = 8

    /// [E] round18 §0.7 + R19 `bubble-layout.md` — body copy is 17 pt at a
    /// 27.2 pt line height (`.body`). Line spacing is the delta over the real
    /// face's natural line box: Anthropic Sans at 17 pt is 21.25 pt, so
    /// 27.2 − 21.25 = 5.95 (the system face's 20.29 would give 6.91).
    static var userBubbleLineSpacing: CGFloat { markdownLineSpacing }

    // MARK: - Dynamic Type (shared by renderer and measurer)

    /// Resolves the official Code-page type scale for one trait collection.
    ///
    /// Every preset is `.relative` in the official app
    /// (`EVIDENCE/round19/typography-inline.md` §7): body 17 → `.body`,
    /// mono 15 → `.footnote`, aux 13 → `.caption`, H1 24 → `.title3`,
    /// H2 20 → `.headline`, H3+ 17 → `.body`. Line heights use the same
    /// metrics for 27.2 / 24 / 31.2 / 26 and the paragraph leading is the
    /// delta over the resolved face's natural line box — never the unscaled
    /// 27.2 (CANONICAL/06-visuals-assets.md §1.4).
    ///
    /// The renderer (`CodeMarkdownTextLeaf`, from SwiftUI's `dynamicTypeSize`)
    /// and the measurer (`CodeMessageHeightMeasurer`, from the cell's
    /// `UITraitCollection`) both call this one function, so a row cannot
    /// resize itself after the first fit.
    /// Main-actor isolated because it builds `UIFont`/`UIFontMetrics`; every
    /// caller (the SwiftUI leaf, the user bubble and the height measurer) is
    /// already on the main actor.
    @MainActor
    static func codePageTypography(base: TimelineTypographySnapshot,
                                   traits: UITraitCollection?) -> TimelineTypographySnapshot {
        // `UIFontMetrics.scaledValue(for:compatibleWith:)` reads only the
        // content size category, so (base, category) fully determines the
        // result. b1920: `TimelineListLayout.prepare` called this once per
        // item (23 ms per prepare on a 3000-row session). A nil trait
        // collection resolves against the current environment and stays
        // uncached.
        guard CodeMeasureCaches.enabled, let category = traits?.preferredContentSizeCategory else {
            return resolveCodePageTypography(base: base, traits: traits)
        }
        if let memo = codePageTypographyMemo, memo.category == category, memo.base == base {
            return memo.resolved
        }
        let resolved = resolveCodePageTypography(base: base, traits: traits)
        codePageTypographyMemo = (base, category, resolved)
        return resolved
    }

    /// Last resolved scale; the app shows one base and one category at a time.
    @MainActor
    private static var codePageTypographyMemo: (base: TimelineTypographySnapshot,
                                                category: UIContentSizeCategory,
                                                resolved: TimelineTypographySnapshot)?

    @MainActor
    private static func resolveCodePageTypography(base: TimelineTypographySnapshot,
                                                  traits: UITraitCollection?) -> TimelineTypographySnapshot {
        let bodyMetrics = UIFontMetrics(forTextStyle: .body)
        let bodySize = bodyMetrics.scaledValue(
            for: markdownBodySize, compatibleWith: traits)
        let bodyLineHeight = bodyMetrics.scaledValue(
            for: markdownLineHeight, compatibleWith: traits)
        let bodyFont = MarkdownFontFactory.font(
            name: sansFontName, size: bodySize, weight: 400)
        let bodyLineSpacing = max(0, bodyLineHeight - bodyFont.lineHeight)

        let title3 = UIFontMetrics(forTextStyle: .title3)
        let headline = UIFontMetrics(forTextStyle: .headline)
        let headingSizes = [
            title3.scaledValue(for: markdownHeadings[0], compatibleWith: traits),
            headline.scaledValue(for: markdownHeadings[1], compatibleWith: traits),
            bodyMetrics.scaledValue(for: markdownHeadings[2], compatibleWith: traits),
        ]
        let headingLineHeights = [
            title3.scaledValue(for: markdownHeadingLineHeights[0], compatibleWith: traits),
            headline.scaledValue(for: markdownHeadingLineHeights[1], compatibleWith: traits),
            bodyMetrics.scaledValue(for: markdownHeadingLineHeights[2], compatibleWith: traits),
        ]

        let monoMetrics = UIFontMetrics(forTextStyle: .footnote)
        let monoSize = monoMetrics.scaledValue(
            for: markdownInlineCodeSize, compatibleWith: traits)
        let monoLineHeight = monoMetrics.scaledValue(
            for: markdownInlineCodeLineHeight, compatibleWith: traits)
        let monoFont = MarkdownFontFactory.font(
            name: monoFontName, size: monoSize, weight: 400)
        let monoLineSpacing = max(0, monoLineHeight - monoFont.lineHeight)

        var resolved = base
        resolved.body = bodySize
        resolved.lineSpacing = bodyLineSpacing
        // paragraphSpacingMultiplier = 1.0, resolved against the scaled size.
        resolved.paragraphSpacing = bodySize
        resolved.headings = headingSizes
        resolved.inlineCodeRatio = bodySize > 0 ? monoSize / bodySize : base.inlineCodeRatio
        resolved.codeBlockRatio = bodySize > 0 ? monoSize / bodySize : base.codeBlockRatio
        resolved.codeBlockLineSpacingRatio = monoSize > 0
            ? monoLineSpacing / monoSize
            : base.codeBlockLineSpacingRatio
        resolved.inlineCodePin = monoSize
        resolved.codeBlockPin = monoSize
        if let category = traits?.preferredContentSizeCategory {
            resolved.dynamicType = category.rawValue
        }
        resolved.codeMarkdownRoles = CodePageMarkdownRoles(
            headingSizes: headingSizes,
            headingLineHeights: headingLineHeights,
            headingTopSpacingMultiplier: markdownHeadingTopSpacingMultiplier,
            headingBottomSpacingMultiplier: markdownHeadingBottomSpacingMultiplier,
            bodyLineSpacing: bodyLineSpacing,
            inlineCodeSize: monoSize,
            inlineCodeLineSpacing: monoLineSpacing,
            listIndent: markdownListIndent,
            // Item pitch = paragraph-after = body size × 1.0.
            listSpacing: bodySize)
        return resolved
    }
}

extension TimelineTypographySnapshot {
    /// The Code page's resolved type scale for a UIKit trait collection (the
    /// measurement side). Main-actor isolated with the font factory.
    @MainActor
    func resolvedForCodePage(traits: UITraitCollection?) -> TimelineTypographySnapshot {
        CodePageTheme.codePageTypography(base: self, traits: traits)
    }

    /// The same scale from a `UIContentSizeCategory` (the SwiftUI render side,
    /// which maps its `dynamicTypeSize` onto this category).
    @MainActor
    func resolvedForCodePage(category: UIContentSizeCategory) -> TimelineTypographySnapshot {
        resolvedForCodePage(
            traits: UITraitCollection(preferredContentSizeCategory: category))
    }
}
