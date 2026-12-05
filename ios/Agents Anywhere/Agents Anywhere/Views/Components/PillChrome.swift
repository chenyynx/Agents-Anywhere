import SwiftUI
import UIKit

/// The official `PillChrome`: a solid capsule fill, a one-pixel hairline
/// (`StrokeBorder`) and a soft shadow. Shared by the end-of-turn Diff pill
/// (`TurnSummaryBand`) and the bottom toast that takes its place
/// (`BottomToastSlot`), so the two read as one surface.
///
/// Values are the Diff pill's, moved here unchanged (notice redesign v1):
/// 12 pt horizontal / 6 pt vertical padding around the label, a 33 pt
/// minimum height (the official `CodePillLabel`: 6 pt padding around a
/// 21 pt line box), `bg000` fill and a 1 px hairline. A caller
/// may override the fill with a design token (the pending-send capsule uses
/// the user-bubble fill).
struct PillChrome: ViewModifier {
    /// The capsule's minimum height. The Diff pill keeps the official 33 pt;
    /// the toast measures ~44 pt in the official capture.
    var minHeight: CGFloat = 33
    /// Nil keeps the official pill's `bg000` surface; the pending-send
    /// status capsule passes the user-bubble fill from the design's token
    /// table so it reads as part of the waiting bubble above it.
    var fillOverride: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: minHeight)
            .background(Capsule().fill(fill))
            // Official `PillChrome` is fill + StrokeBorder + optional shadow.
            // The hairline measures #BBBBBB in the clean 3x capture; video
            // compression washed it out, so it must not be dropped.
            .overlay(
                Capsule().strokeBorder(
                    borderColor,
                    lineWidth: 1 / max(displayScale, 1)
                )
            )
            .shadow(color: PillChrome.shadowColor(colorScheme), radius: 4, y: 1)
    }

    private var fill: Color {
        // The official pill is solid white on the light page (#F9F9F7) and
        // the elevated dark surface in dark mode; secondarySystemBackground
        // read as a grey, page-toned capsule in light mode.
        fillOverride ?? PillChrome.surfaceFill(colorScheme)
    }

    private var borderColor: Color {
        PillChrome.hairlineColor(colorScheme)
    }

    /// The shared surface/hairline/shadow of the Diff pill and the floating
    /// notice card (pp 2026-12-05).
    ///
    /// Official `bg000` (`AppTheme.composerTileBackground`): light #FFFFFF,
    /// dark #20201F. `systemBackground` matched in light mode but resolves
    /// to pure #000000 on the non-elevated dark page, so our dark Diff pill
    /// read as a black hole. The official dark capsule samples #202020 in
    /// the user's capture IMG_0175 (「已复制消息」 toast, 2026-12-06) over the
    /// #151515 page; ours sampled #000000 in IMG_0176.
    static func surfaceFill(_ scheme: ColorScheme) -> Color {
        AppTheme.composerTileBackground(scheme)
    }

    /// The official white pill's hairline measures #BBBBBB (186,186,186) in a
    /// 3x PNG: one pixel, crisp, same width as ours.
    ///
    /// Dark mode reuses the code card's hairline (official `CodeBlockContent`
    /// border, `CodePageTheme.codeCardBorderUIColor`: #E1E0D9 at 30%). The
    /// official dark capsule's rim samples #333333–#414141 over its #202020
    /// fill in IMG_0175, the same as our code card's edge (#323232–#363636)
    /// in IMG_0176; white 12% rendered too faint.
    static func hairlineColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(uiColor: CodePageTheme.codeCardBorderUIColor
                .resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))
            : Color(white: 187.0 / 255.0)
    }

    static func shadowColor(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.30 : 0.06)
    }
}

extension View {
    /// Wraps the view in the shared `PillChrome` capsule.
    func pillChrome(minHeight: CGFloat = 33, fill: Color? = nil) -> some View {
        modifier(PillChrome(minHeight: minHeight, fillOverride: fill))
    }
}
