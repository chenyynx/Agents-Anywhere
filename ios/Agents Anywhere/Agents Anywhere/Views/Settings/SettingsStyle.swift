import SwiftUI

/// Geometry and chrome for the settings screens, measured from the official
/// app's 3x screenshots (2026-11-11; re-measured 2026-12-06 on IMG_0185/
/// IMG_0190 at 2.405 px/pt): paper page (#F9F9F7), white cards inset 16 pt
/// with a 28 pt radius, 50 pt rows, a 28 pt icon column (ink 18-20 pt) whose
/// hairlines start at the title column (57 pt) and stop 20 pt short of the
/// card edge, 17 pt labels, 15.5 pt values and a 15 pt section header.
nonisolated enum SettingsStyle {
    static let inset: CGFloat = 16
    static let cardRadius: CGFloat = 28
    static let rowMinHeight: CGFloat = 50
    static let rowPadding: CGFloat = 16
    static let iconFrame: CGFloat = 28
    static let iconGap: CGFloat = 13
    /// Hairlines start where the row text starts (16 + 28 + 13).
    static let dividerLeading: CGFloat = 57
    /// Official hairline ends 48 px (20 pt) before the card edge (IMG_0190).
    static let dividerTrailing: CGFloat = 20
    /// Row glyph: official icon ink 17.9-20.4 pt (IMG_0190 功能 / 链接打开方式).
    static let iconSize: CGFloat = 20
    /// Text sizes (IMG_0190): label glyph 33 px ⇒ 17 pt, value glyph 29-30 px
    /// ⇒ 15.5 pt, header 27 px ⇒ 15 pt, footnote 24 px ⇒ 13 pt.
    static let labelSize: CGFloat = 17
    static let valueSize: CGFloat = 15.5
    static let headerSize: CGFloat = 15
    static let footnoteSize: CGFloat = 13
    /// Disclosure caret (`anthropicon.caretRight`): official ink 5.8×10.8 pt,
    /// right edge 27 pt from the card edge (16 row padding + 11).
    static let caretSize: CGFloat = 10.8
    static let caretTrailing: CGFloat = 11
    /// Menu-row caret (`anthropicon.caretUpDown`): ink 6.7×10.4 pt, right edge
    /// 21.6 pt from the card edge (16 + 5.6).
    static let menuCaretSize: CGFloat = 10.4
    static let menuCaretTrailing: CGFloat = 5.6
    static let sectionGap: CGFloat = 24
    static let headerGap: CGFloat = 8

    /// The official UI face (the same one the Code page uses). CJK falls back
    /// to the system face at the same point size, which is why the sampled
    /// sizes below read smaller than the SF-numbers they replace.
    static let fontName = "AnthropicSansMobileVariable-TextRegular"

    static func text(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom(fontName, size: size, relativeTo: .body).weight(weight)
    }

    static func background(_ scheme: ColorScheme) -> Color {
        AppTheme.composerSheetBackground(scheme)
    }

    static func card(_ scheme: ColorScheme) -> Color {
        AppTheme.composerTileBackground(scheme)
    }

    static func ink(_ scheme: ColorScheme) -> Color {
        AppTheme.composerControlGlyph(scheme)
    }

    /// Values, subtitles, footnotes and the account card's email line: the
    /// official secondary ink is the row-icon tone (darkest pixels 65-68 on
    /// IMG_0185/0190, the same reading as the icons), not the lighter
    /// system secondary.
    static func secondary(_ scheme: ColorScheme) -> Color {
        AppTheme.composerRowIcon(scheme)
    }

    /// Section header: the same tone as the icons (official 「应用」 reads
    /// 68 vs icon 71 on IMG_0190; the old #7A7973 read 110).
    static func header(_ scheme: ColorScheme) -> Color {
        AppTheme.composerRowIcon(scheme)
    }

    /// Disclosure caret: #888781 light (IMG_0190 reads 128,128,124), the
    /// connector rows' token.
    static func caret(_ scheme: ColorScheme) -> Color {
        ConnectorStyle.rowChevron(scheme)
    }

    static func icon(_ scheme: ColorScheme) -> Color {
        AppTheme.composerRowIcon(scheme)
    }

    /// Official hairline in the settings cards: #E6E6E6 light.
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.12)
            : Color(red: 230.0 / 255.0, green: 230.0 / 255.0, blue: 230.0 / 255.0)
    }

    static func controlTint(_ scheme: ColorScheme) -> Color {
        AppTheme.pickerCheckmark(scheme)
    }

    /// Destructive rows (sign out, clear cache, clear diagnostics, remove
    /// photo). The official `danger00` token: sRGB light
    /// (0.557, 0.149, 0.149) = #8E2626, dark (0.957, 0.671, 0.671) = #F4ABAB —
    /// the same pair as `CodePageTheme.danger00Color` and
    /// `ConnectorStyle.dangerInk`, never the system red.
    static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(.sRGB, red: 0.957, green: 0.671, blue: 0.671)
            : Color(.sRGB, red: 0.557, green: 0.149, blue: 0.149)
    }
}

/// The scrolling page behind every settings screen: paper background, inline
/// title, and (on the root) the circular close key.
struct SettingsScreen<Content: View>: View {
    let title: String
    var close: (() -> Void)?
    var closeDisabled = false
    /// Vertical gap between sections. The connector screens measure 16 pt
    /// between a card and the next header-less section (official capture),
    /// while the general settings pages keep 24.
    var sectionSpacing: CGFloat = SettingsStyle.sectionGap
    var topPadding: CGFloat = 10
    private let content: Content
    @Environment(\.colorScheme) private var colorScheme

    init(title: String, close: (() -> Void)? = nil, closeDisabled: Bool = false,
         sectionSpacing: CGFloat = SettingsStyle.sectionGap,
         topPadding: CGFloat = 10,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.close = close
        self.closeDisabled = closeDisabled
        self.sectionSpacing = sectionSpacing
        self.topPadding = topPadding
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: sectionSpacing) {
                content
            }
            .padding(.horizontal, SettingsStyle.inset)
            .padding(.top, topPadding)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .background(SettingsStyle.background(colorScheme).ignoresSafeArea())
        .toolbarBackground(SettingsStyle.background(colorScheme), for: .navigationBar)
        .toolbarBackgroundVisibility(.visible, for: .navigationBar)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let close {
                SheetCloseToolbar(disabled: closeDisabled, action: close)
            }
        }
    }
}

/// A titled white card. Rows live inside with `SettingsRowDivider` between
/// them; the optional footer sits 8 pt under the card like the official
/// settings explanations.
struct SettingsSection<Content: View>: View {
    var header: String?
    var footer: String?
    /// Connector pages pin the header to the fixed official face (13 pt)
    /// instead of the Dynamic-Type-scaled settings one.
    var headerFont: Font?
    /// Official connector captures keep 10.35 pt between header and card.
    var headerSpacing: CGFloat?
    private let content: Content
    @Environment(\.colorScheme) private var colorScheme

    init(_ header: String? = nil, footer: String? = nil,
         headerFont: Font? = nil, headerSpacing: CGFloat? = nil,
         @ViewBuilder content: () -> Content) {
        self.header = header
        self.footer = footer
        self.headerFont = headerFont
        self.headerSpacing = headerSpacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: headerSpacing ?? SettingsStyle.headerGap) {
            if let header {
                Text(header)
                    .font(headerFont ?? SettingsStyle.text(SettingsStyle.headerSize))
                    .foregroundStyle(SettingsStyle.header(colorScheme))
                    // Official headers sit 36 pt from the screen edge — 20 pt
                    // further than the card's 16 pt inset (pp 2026-11-20).
                    .padding(.leading, 20)
            }
            VStack(spacing: 0) {
                content
            }
            .background(SettingsStyle.card(colorScheme),
                        in: RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous))
            if let footer {
                Text(footer)
                    .font(SettingsStyle.text(SettingsStyle.footnoteSize))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }
        }
    }
}

/// The visual body shared by tap and navigation rows.
struct SettingsRowLabelContent: View {
    let icon: String
    let title: String
    var subtitle: String?
    var value: String?
    var showsChevron = true
    var showsStatusDot = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: SettingsStyle.iconGap) {
            // Official settings rows measure 18-20 pt of icon ink; 18 keeps
            // the rows equal to the official size while the lighter v1
            // rendition keeps the stroke in the official 1.3-1.6 pt band
            // (pp 2026-11-20).
            AppSymbol(icon, size: SettingsStyle.iconSize)
                .frame(width: SettingsStyle.iconFrame)
                .foregroundStyle(SettingsStyle.icon(colorScheme))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(SettingsStyle.text(SettingsStyle.labelSize))
                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(SettingsStyle.text(SettingsStyle.valueSize))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                }
            }
            Spacer(minLength: 8)
            if let value, !value.isEmpty {
                Text(value)
                    .font(SettingsStyle.text(SettingsStyle.valueSize))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if showsStatusDot {
                DiagnosticsStatusDot()
            }
            if showsChevron {
                AppSymbol("anthropicon.caretRight", size: SettingsStyle.caretSize)
                    .foregroundStyle(SettingsStyle.caret(colorScheme))
                    .padding(.trailing, SettingsStyle.caretTrailing)
            }
        }
        .padding(.horizontal, SettingsStyle.rowPadding)
        .padding(.vertical, 12)
        .frame(minHeight: SettingsStyle.rowMinHeight)
        .contentShape(Rectangle())
    }
}

/// One tappable row: icon, 17 pt title (+ optional 15 pt subtitle), optional
/// trailing value, optional status dot, chevron.
struct SettingsDisclosureRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    var value: String?
    var showsChevron = true
    var isEnabled = true
    var showsStatusDot = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SettingsRowLabelContent(icon: icon, title: title, subtitle: subtitle,
                                    value: value, showsChevron: showsChevron,
                                    showsStatusDot: showsStatusDot)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// A push row with the same body; the label keeps the system link behaviour.
struct SettingsNavigationRow<Destination: View>: View {
    let icon: String
    let title: String
    var subtitle: String?
    var value: String?
    var showsStatusDot = false
    let destination: Destination

    var body: some View {
        NavigationLink {
            destination
        } label: {
            SettingsRowLabelContent(icon: icon, title: title, subtitle: subtitle,
                                    value: value, showsStatusDot: showsStatusDot)
        }
        .buttonStyle(.plain)
    }
}

/// A switch row with the same icon/title geometry as the disclosure rows.
struct SettingsToggleRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool
    var isEnabled = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: SettingsStyle.iconGap) {
                AppSymbol(icon, size: SettingsStyle.iconSize)
                    .frame(width: SettingsStyle.iconFrame)
                    .foregroundStyle(SettingsStyle.icon(colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(SettingsStyle.text(SettingsStyle.labelSize))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(SettingsStyle.text(SettingsStyle.valueSize))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                }
            }
        }
        .toggleStyle(.switch)
        .tint(SettingsStyle.controlTint(colorScheme))
        .padding(.horizontal, SettingsStyle.rowPadding)
        .padding(.vertical, 8)
        .frame(minHeight: SettingsStyle.rowMinHeight)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// One option of a `SettingsMenuRow`: the stored raw value, its title, and
/// the glyph shown in front of it in the menu.
struct SettingsMenuOption: Identifiable {
    let id: String
    let title: String
    /// Menu artwork in front of the title; nil for a plain text option
    /// (sizes, counts) where a glyph would only be decoration.
    var symbol: String? = nil
}

/// A setting whose value is chosen in a native menu instead of a second-level
/// page (pp 2026-11-18): the row shows the current value with the system's
/// up/down chevron on its trailing edge, and tapping the row opens the system
/// menu with the checkmark on the active option.
struct SettingsMenuRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    let value: String
    let options: [SettingsMenuOption]
    @Binding var selection: String
    @Environment(\.colorScheme) private var colorScheme

    init(icon: String, title: String, subtitle: String? = nil, value: String,
         options: [SettingsMenuOption], selection: Binding<String>) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.options = options
        self._selection = selection
    }

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options) { option in
                    if let symbol = option.symbol {
                        Label {
                            Text(option.title)
                        } icon: {
                            MenuArtwork(name: symbol)
                        }
                        .tag(option.id)
                    } else {
                        Text(option.title)
                            .tag(option.id)
                    }
                }
            }
        } label: {
            HStack(spacing: SettingsStyle.iconGap) {
                AppSymbol(icon, size: SettingsStyle.iconSize)
                    .frame(width: SettingsStyle.iconFrame)
                    .foregroundStyle(SettingsStyle.icon(colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(SettingsStyle.text(SettingsStyle.labelSize))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(SettingsStyle.text(SettingsStyle.valueSize))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                }
                Spacer(minLength: 8)
                Text(value)
                    .font(SettingsStyle.text(SettingsStyle.valueSize))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
                AppSymbol("anthropicon.caretUpDown", size: SettingsStyle.menuCaretSize)
                    .foregroundStyle(SettingsStyle.icon(colorScheme))
                    .padding(.trailing, SettingsStyle.menuCaretTrailing)
            }
            .padding(.horizontal, SettingsStyle.rowPadding)
            .padding(.vertical, 12)
            .frame(minHeight: SettingsStyle.rowMinHeight)
            .contentShape(Rectangle())
        }
        // The system's default order is proximity-based and flips the list
        // when the menu opens upward; a settings choice reads top-to-bottom.
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

/// An option row for pickers (appearance, accent, cache limits…): optional
/// leading colour dot or icon, title + subtitle, checkmark when selected.
struct SettingsSelectRow: View {
    var icon: String?
    var leadingColor: Color?
    let title: String
    var subtitle: String?
    var isSelected = false
    var isEnabled = true
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: SettingsStyle.iconGap) {
                if let leadingColor {
                    Circle()
                        .fill(leadingColor)
                        .frame(width: 22, height: 22)
                        .frame(width: SettingsStyle.iconFrame)
                } else if let icon {
                    AppSymbol(icon, size: SettingsStyle.iconSize)
                        .frame(width: SettingsStyle.iconFrame)
                        .foregroundStyle(SettingsStyle.icon(colorScheme))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(SettingsStyle.text(SettingsStyle.labelSize))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(SettingsStyle.text(SettingsStyle.valueSize))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    AppSymbol("anthropicon.check", size: 15)
                        .foregroundStyle(SettingsStyle.controlTint(colorScheme))
                }
            }
            .padding(.horizontal, SettingsStyle.rowPadding)
            .padding(.vertical, 12)
            .frame(minHeight: SettingsStyle.rowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A custom-content row (text fields, progress, previews) with the same
/// horizontal padding and minimum height.
struct SettingsRowContainer<Content: View>: View {
    var minHeight: CGFloat = SettingsStyle.rowMinHeight
    var verticalPadding: CGFloat = 12
    private let content: Content

    init(minHeight: CGFloat = SettingsStyle.rowMinHeight, verticalPadding: CGFloat = 12,
         @ViewBuilder content: () -> Content) {
        self.minHeight = minHeight
        self.verticalPadding = verticalPadding
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, SettingsStyle.rowPadding)
            .padding(.vertical, verticalPadding)
            .frame(minHeight: minHeight)
    }
}

/// The hairline between rows; leading aligns with the title column.
struct SettingsRowDivider: View {
    var leading: CGFloat = SettingsStyle.dividerLeading
    /// Connector cards stop 20 pt short of the trailing edge (official
    /// 2026-11-24 captures); plain settings keep the 14 pt inset.
    var trailing: CGFloat = SettingsStyle.dividerTrailing
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(SettingsStyle.hairline(colorScheme))
            .frame(height: 1)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
    }
}
