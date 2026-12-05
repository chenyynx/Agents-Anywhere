import SwiftUI

/// Web's Lucide paths rendered as native template vectors. Native controls keep
/// their system drawing; app-owned actions share this mapping across screens.
struct AppSymbol: View {
    let name: String
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 20
    /// Set for chrome the official app draws at a fixed size whatever the
    /// text size: its settings icons and carets stay 48 / 26 px while the
    /// labels follow Dynamic Type (IMG_0190 vs IMG_0192, 2026-12-06: ours
    /// scaled to 0.85 and read 41 / 21 px on the same phone).
    private let fixedSize: CGFloat?

    init(_ name: String, size: CGFloat = 20) {
        self.name = name
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        fixedSize = nil
    }

    init(_ name: String, fixed size: CGFloat) {
        self.name = name
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
        fixedSize = size
    }

    private var image: Image {
        if let asset = AppSymbolAssets.names[name] { Image(asset) }
        else { Image("aa-CircleHelp") }
    }

    /// Ink share of the frame for artwork whose mapping moved to a tighter
    /// viewBox. `stop.fill` was Lucide `aa-SquareFilled` (an 18-unit square in
    /// a 24 viewBox: ink = 0.75 of the frame) until 087c4a03 (2026-12-05)
    /// mapped it to `anthropicon.stopFilled`, whose square fills its whole
    /// 9.52 viewBox. Every caller's size was tuned on the Lucide ink (the
    /// composer's 18 → 13.5 pt square, a8229752), so the new artwork draws at
    /// the old ink inside the same frame: no caller's layout moves.
    private static let inkScale: [String: CGFloat] = ["stop.fill": 0.75]

    var body: some View {
        let side = fixedSize ?? size
        let ink = side * (Self.inkScale[name] ?? 1)
        return image.resizable().scaledToFit()
            .frame(width: ink, height: ink)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }

    func resizable() -> Image { image.resizable() }
}

extension Label where Title == Text, Icon == AppSymbol {
    init(_ title: String, appSymbol: String) {
        self.init { Text(verbatim: title) } icon: { AppSymbol(appSymbol) }
    }
    /// Menu rows draw the official artwork at the system menu scale — smaller
    /// than the 20 pt row icons the other initializers keep (pp 2026-11-19).
    init(_ title: String, appSymbol: String, size: CGFloat) {
        self.init { Text(verbatim: title) } icon: { AppSymbol(appSymbol, size: size) }
    }
    init(_ title: LocalizedStringResource, appSymbol: String) {
        self.init { Text(title) } icon: { AppSymbol(appSymbol) }
    }
}

extension Button where Label == SwiftUI.Label<Text, AppSymbol> {
    init(_ title: String, appSymbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.init(role: role, action: action) { SwiftUI.Label(title, appSymbol: appSymbol) }
    }
}

extension ContentUnavailableView where Label == SwiftUI.Label<Text, AppSymbol>, Description == Text?, Actions == EmptyView {
    init(_ title: String, appSymbol: String, description: Text? = nil) {
        self.init {
            SwiftUI.Label { Text(verbatim: title) } icon: { AppSymbol(appSymbol, size: 36) }
        } description: { description }
    }
}

enum AppFileSymbol {
    /// Same extension groups as Web's FileTypeIcon.
    static func name(for filename: String) -> String {
        let ext = filename.lowercased().split(separator: ".").last.map(String.init) ?? ""
        if ["png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "ico"].contains(ext) { return "doc.text.image" }
        if ["zip", "tar", "gz", "7z", "rar"].contains(ext) { return "doc.zipper" }
        if ["mp3", "wav", "ogg", "aac", "m4a"].contains(ext) { return "music.note" }
        if ["mp4", "mov", "webm", "avi"].contains(ext) { return "video" }
        if ["csv", "xlsx", "xls"].contains(ext) { return "tablecells" }
        if ["ts", "tsx", "js", "jsx", "json", "py", "rs", "go", "java", "c", "cpp", "h", "css", "html", "vue", "sh", "yaml", "yml", "toml", "swift"].contains(ext) { return "doc.text.magnifyingglass" }
        if ["md", "mdx", "txt", "log", "pdf"].contains(ext) { return "doc.text" }
        return "doc"
    }
}

/// Menu-row artwork at its natural size. iOS renders menu labels through its
/// own image slot: a resizable SwiftUI view is shrunk to that slot whatever
/// frame it declares (a declared 28 still measured 11 pt of ink on device),
/// while an image with a declared intrinsic size keeps it
/// (pp 2026-11-20, experiment A).
struct MenuArtwork: View {
    let name: String
    /// Destructive rows draw a pre-coloured rendition. The menu rasters this
    /// view into a template image tinted with the action colour's shape: red
    /// never reaches the icon through the destructive role, and an explicit
    /// foregroundStyle is dropped as well (b1375 device check: red title,
    /// black icon). So the red is part of the artwork, rendered as original.
    var destructive = false

    private static let redArtwork: [String: String] = [
        "anthropicon.archive": "anthropicon.archive.red",
        "anthropicon.trash": "anthropicon.trash.red",
    ]

    var body: some View {
        if destructive, let red = Self.redArtwork[name] {
            Image(red).renderingMode(.original)
        } else {
            Image(name).renderingMode(.template)
        }
    }
}

extension Label where Title == Text, Icon == MenuArtwork {
    init(_ title: String, menuSymbol: String, destructive: Bool = false) {
        self.init { Text(verbatim: title) } icon: { MenuArtwork(name: menuSymbol, destructive: destructive) }
    }
}
