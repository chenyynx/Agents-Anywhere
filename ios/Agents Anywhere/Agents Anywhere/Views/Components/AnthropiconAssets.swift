import SwiftUI
import UIKit

/// One of the official Anthropicon size presets. The raw value is the preset
/// order; the artwork extents live in `AnthropiconAssets.table`.
nonisolated enum AnthropiconSize: Int, CaseIterable, Sendable {
    case small = 0
    case medium = 1
    case large = 2
}

/// The official Anthropicon artwork, shipped from the app bundle's
/// `ClaudeDesignSystem_ClaudeIcons.bundle/Assets.car`. The collapsed-row
/// icons are the 1023 (1.261023.20) SVG bytes (R28 §5.1/§U-A.2); the table's
/// extents come from the official `DATA/anthropicon-map.tsv`.
///
/// The SVGs are vector assets; each row below is the **drawn artwork extent**
/// at the small / medium / large preset. The official slot size (16 / 20 /
/// 24 pt) is larger than the artwork, which is why the icons are pinned to
/// these extents instead of the slot.
nonisolated enum AnthropiconAssets {
    static func pointSize(_ name: String, _ size: AnthropiconSize) -> CGSize? {
        guard let sizes = table[name],
              sizes.indices.contains(size.rawValue) else { return nil }
        return sizes[size.rawValue]
    }

    /// Name → `[small, medium, large]` artwork extents.
    static let table: [String: [CGSize]] = [
        "anthropicon.eye": [size(15, 11), size(17, 13), size(20, 15)],
        "anthropicon.edit": [size(14, 14), size(16, 16), size(19, 19)],
        "anthropicon.file": [size(11, 15), size(13, 17), size(15, 20)],
        "anthropicon.folder": [size(15, 13), size(17, 15), size(20, 18)],
        "anthropicon.image": [size(13, 13), size(15, 15), size(18, 18)],
        "anthropicon.chart": [size(13, 13), size(15, 15), size(18, 18)],
        "anthropicon.slides": [size(15, 11), size(17, 13), size(20, 15)],
        "anthropicon.spreadsheet": [size(15, 11), size(17, 13), size(20, 15)],
        "anthropicon.code": [size(15, 12), size(17, 14), size(19, 16)],
        "anthropicon.prompt": [size(15, 11), size(17, 13), size(20, 15)],
        "anthropicon.search": [size(15, 15), size(17, 17), size(20, 20)],
        "anthropicon.globe": [size(14, 14), size(16, 16), size(18, 19)],
        "anthropicon.checklist": [size(14, 14), size(15, 15), size(18, 18)],
        "anthropicon.tasks": [size(14, 14), size(15, 16), size(18, 19)],
        "anthropicon.tool": [size(15, 13), size(17, 15), size(20, 18)],
        "anthropicon.caretDown": [size(13, 8), size(15, 8), size(18, 10)],
        "anthropicon.caretRight": [size(8, 13), size(8, 15), size(10, 18)],
        "anthropicon.arrowDown": [size(11, 12), size(12, 13), size(14, 15)],
        // Official `arrowsOut` (the queued-message menu's 「显示完整消息」):
        // a horizontal double arrow, 13.88 x 5.77 viewBox at the large preset.
        "anthropicon.arrowsOut": [size(15, 6), size(17, 7), size(20, 8)],
        // Official clipboard (the queued copy toast's 「已复制」).
        "anthropicon.clipboard": [size(11, 16), size(13, 18), size(15, 21)],
        "anthropicon.extendedThinking": [size(14, 14), size(16, 16), size(19, 19)],
        "anthropicon.copy": [size(14, 14), size(16, 16), size(19, 19)],
        "anthropicon.expand": [size(13, 13), size(15, 15), size(18, 18)],
        "anthropicon.check": [size(13, 9), size(15, 10), size(17, 12)],
        "anthropicon.warning": [size(15, 13), size(17, 15), size(20, 18)],
        "anthropicon.play": [size(13, 15), size(15, 17), size(18, 20)],
        "anthropicon.speaker": [size(15, 15), size(17, 17), size(20, 20)],
        "anthropicon.thumbsUp": [size(13, 14), size(15, 16), size(17, 19)],
        "anthropicon.thumbsDown": [size(13, 14), size(15, 16), size(17, 19)],
        "anthropicon.agentsSimple": [size(15, 12), size(17, 13), size(20, 15)],
        "anthropicon.codeBlock": [size(15, 12), size(17, 13), size(20, 16)],
        "anthropicon.commandLinePrompt": [size(11, 10), size(12, 11), size(14, 13)],
        "anthropicon.share": [size(13, 14), size(15, 16), size(18, 19)],
        // R28 §4.1 — the four row icons AA did not ship. Artwork extents are
        // the official `anthropicon-map.tsv` point sizes (100/200/300 dpi),
        // the same source as every other entry in this table.
        "anthropicon.listBullet": [size(13, 12), size(15, 14), size(18, 16)],
        // Device card / session environment glyph. Official point sizes from
        // `DATA/anthropicon-map.tsv` (15×11 / 17×13 / 20×15); the extracted SVG
        // is from 1.261005.20 via carfile-go.
        "anthropicon.laptop": [size(15, 11), size(17, 13), size(20, 15)],
        // Official working-state arc (Code tab session row).
        "anthropicon.spinner": [size(14, 14), size(16, 16), size(19, 19)],
        "anthropicon.fileAdd": [size(11, 15), size(13, 17), size(15, 20)],
        "anthropicon.agentSimple": [size(10, 10), size(11, 11), size(13, 13)],
        "anthropicon.wrench": [size(14, 14), size(16, 16), size(19, 19)],
        // The drawer's top-left mark (pp 2026-11-18: 用官方左上角图标). Point
        // sizes per `DATA/anthropicon-map.tsv`, same source as the rest.
        "anthropicon.menu": [size(13, 11), size(15, 13), size(17, 15)],
        "anthropicon.large.menu": [size(14, 12), size(16, 14), size(18, 16)],
        // The official dismiss X (`DismissXButton`). Point sizes per
        // `DATA/anthropicon-map.tsv` (10×10 / 11×11 / 13×13); the SVG is the
        // A variant from R24 `dismiss-x-button.md` §2.4 (1.261005.20).
        "anthropicon.x": [size(10, 10), size(11, 11), size(13, 13)],
    ]

    private static func size(_ width: CGFloat, _ height: CGFloat) -> CGSize {
        CGSize(width: width, height: height)
    }
}

/// Draws one official Anthropicon at its official artwork extent.
struct AnthropiconView: View {
    let name: String
    var size: AnthropiconSize = .large

    var body: some View {
        Group {
            if let extent = AnthropiconAssets.pointSize(name, size) {
                Image(name)
                    .resizable()
                    .scaledToFit()
                    .frame(width: extent.width, height: extent.height)
            } else {
                Image(name)
                    .resizable()
                    .scaledToFit()
            }
        }
        .accessibilityHidden(true)
    }
}
