import SwiftUI

/// 外观: the official three preview tiles (light / dark / follow system).
/// The settings root shows the picker inline in its own card, like the
/// official 「外观」 section; this page keeps the same picker for any link
/// that still pushes it.
struct AppearanceSettingsView: View {
    var body: some View {
        SettingsScreen(title: String(localized: "Appearance")) {
            AppearancePickerCard()
        }
    }
}

/// The official 「外观」 card, replicated from IMG_0190 (2026-12-06,
/// 945 px wide = 2.405 px/pt):
/// - card padding 19 pt left/right (46 px), 14.5 pt over the tiles (35 px);
/// - three tiles 8 pt apart (19 px), each 68 pt high (164 px);
/// - the label 8 pt under its tile, 12 pt (glyph 23 px vs the 17 pt row
///   label's 33 px); blue and the blue ring on the selected tile.
struct AppearancePickerCard: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceValue = AppAppearance.system.rawValue
    @Environment(\.colorScheme) private var colorScheme

    /// Official order: light, dark, system.
    private let options: [AppAppearance] = [.light, .dark, .system]

    var body: some View {
        HStack(alignment: .top, spacing: AppearanceTileMetrics.tileGap) {
            ForEach(options) { appearance in
                let isSelected = appearanceValue == appearance.rawValue
                Button {
                    appearanceValue = appearance.rawValue
                } label: {
                    VStack(spacing: AppearanceTileMetrics.labelGap) {
                        AppearancePreviewTile(appearance: appearance, isSelected: isSelected)
                        Text(appearance.title)
                            .font(SettingsStyle.text(AppearanceTileMetrics.labelSize))
                            .foregroundStyle(isSelected
                                             ? SettingsStyle.controlTint(colorScheme)
                                             : AppTheme.text300(colorScheme))
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, AppearanceTileMetrics.cardHorizontalPadding)
        .padding(.top, AppearanceTileMetrics.cardTopPadding)
        .padding(.bottom, AppearanceTileMetrics.cardBottomPadding)
        .frame(maxWidth: .infinity)
        .background(SettingsStyle.card(colorScheme),
                    in: RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous))
    }
}

/// Every number below is read off IMG_0190 at 2.405 px/pt.
private enum AppearanceTileMetrics {
    static let cardHorizontalPadding: CGFloat = 19
    static let cardTopPadding: CGFloat = 14.5
    static let cardBottomPadding: CGFloat = 15
    static let tileGap: CGFloat = 8
    static let labelGap: CGFloat = 8
    /// Label: official 「浅色」 49 px wide vs ours 44 px at 12 (IMG_0190 vs
    /// IMG_0192) ⇒ 13; ink text300 (darkest pixel 38 vs our black 0).
    static let labelSize: CGFloat = 13
    /// Outer tile: 164 px high; its window sits 8 pt (19-20 px) inside.
    static let tileHeight: CGFloat = 68
    static let windowInset: CGFloat = 8
    /// Corner fits on the dark tile: outer ≈ 16 pt, window ≈ 8 pt (concentric).
    static let tileRadius: CGFloat = 16
    static let windowRadius: CGFloat = 8
    /// Two text bars, 3 pt high (7 px), 40 and 28 pt long (96 / 67 px), 8 pt
    /// from the window's top-left, 7 pt pitch (17 px).
    static let barHeight: CGFloat = 3
    static let barWidths: [CGFloat] = [40, 28]
    static let barPitch: CGFloat = 7
    /// The dot: 12 pt (28 px), 8 pt from the window's bottom-right.
    static let dotSize: CGFloat = 12
    /// Selected ring: 4 px of solid blue ≈ 5 device px = 5/3 pt.
    static let ringWidth: CGFloat = 5.0 / 3.0
    static let hairline: CGFloat = 1.0 / 3.0
}

/// One tile: a miniature of the app in the scheme it previews — page paper
/// around a card with two text bars and the brand dot. "System" is the light
/// miniature with the dark one over its lower-right half, split corner to
/// corner (the measured diagonal runs from (614, 1673) to (858, 1509)).
private struct AppearancePreviewTile: View {
    let appearance: AppAppearance
    let isSelected: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var outline: RoundedRectangle {
        RoundedRectangle(cornerRadius: AppearanceTileMetrics.tileRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            switch appearance {
            case .light:
                AppearanceMiniature(scheme: .light)
            case .dark:
                AppearanceMiniature(scheme: .dark)
            case .system:
                AppearanceMiniature(scheme: .light)
                AppearanceMiniature(scheme: .dark)
                    .clipShape(LowerRightHalf())
            }
        }
        .frame(height: AppearanceTileMetrics.tileHeight)
        .clipShape(outline)
        .overlay {
            if isSelected {
                outline.strokeBorder(SettingsStyle.controlTint(colorScheme),
                                     lineWidth: AppearanceTileMetrics.ringWidth)
            }
        }
        .contentShape(outline)
    }
}

/// The miniature itself, drawn in the scheme it previews whatever the app's
/// current scheme is: the page and card fills are the app's own tokens for
/// that scheme; the edges and bars are the IMG_0190 samples.
private struct AppearanceMiniature: View {
    let scheme: ColorScheme

    private var outline: RoundedRectangle {
        RoundedRectangle(cornerRadius: AppearanceTileMetrics.tileRadius, style: .continuous)
    }
    private var window: RoundedRectangle {
        RoundedRectangle(cornerRadius: AppearanceTileMetrics.windowRadius, style: .continuous)
    }

    /// Outer edge: light tile 232-237 (≈ the settings hairline #E6E6E6),
    /// dark tile 13 against its 20 paper.
    private var outerEdge: Color {
        scheme == .dark
            ? Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 13.0 / 255.0)
            : SettingsStyle.hairline(.light)
    }

    /// Window edge: 205-210 over white (black ≈ 19%), 71 over #20201F
    /// (white ≈ 17%).
    private var windowEdge: Color {
        scheme == .dark ? Color.white.opacity(0.17) : Color.black.opacity(0.19)
    }

    /// Text bars: light (122, 121, 116), dark (150, 148, 142).
    private var bar: Color {
        scheme == .dark
            ? Color(red: 150.0 / 255.0, green: 148.0 / 255.0, blue: 142.0 / 255.0)
            : Color(red: 122.0 / 255.0, green: 121.0 / 255.0, blue: 116.0 / 255.0)
    }

    var body: some View {
        ZStack {
            outline.fill(AppTheme.composerSheetBackground(scheme))
            window
                .fill(AppTheme.composerTileBackground(scheme))
                .overlay { window.strokeBorder(windowEdge, lineWidth: AppearanceTileMetrics.hairline) }
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading,
                           spacing: AppearanceTileMetrics.barPitch - AppearanceTileMetrics.barHeight) {
                        ForEach(AppearanceTileMetrics.barWidths, id: \.self) { width in
                            Capsule()
                                .fill(bar)
                                .frame(width: width, height: AppearanceTileMetrics.barHeight)
                        }
                    }
                    .padding(AppearanceTileMetrics.windowInset)
                }
                .overlay(alignment: .bottomTrailing) {
                    // Brand clay #D97757 (P3 capture reads 203, 124, 94 on
                    // the dark tile), the Code page's working-mark token.
                    Circle()
                        .fill(CodePageTheme.workingMarkTint.resolved(for: scheme))
                        .frame(width: AppearanceTileMetrics.dotSize, height: AppearanceTileMetrics.dotSize)
                        .padding(AppearanceTileMetrics.windowInset)
                }
                .padding(AppearanceTileMetrics.windowInset)
            outline.strokeBorder(outerEdge, lineWidth: AppearanceTileMetrics.hairline)
        }
    }
}

/// The lower-right half of the tile, split corner to corner.
private struct LowerRightHalf: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
