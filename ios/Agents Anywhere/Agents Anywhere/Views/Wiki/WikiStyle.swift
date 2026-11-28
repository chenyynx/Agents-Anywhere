import SwiftUI

/// Wiki 的视觉层：纸、墨、一条陶土色。
///
/// 颜色只来自 AA 现有 token：纸张底、白卡、墨色文字、发丝线，唯一的
/// accent 是 `AppTheme.claudeTerracotta`。不再用分类彩色块，质感来自
/// 纸纹、层叠阴影和动效。
enum WikiStyle {
    static func background(_ scheme: ColorScheme) -> Color { SettingsStyle.background(scheme) }
    static func card(_ scheme: ColorScheme) -> Color { SettingsStyle.card(scheme) }
    static func ink(_ scheme: ColorScheme) -> Color { SettingsStyle.ink(scheme) }
    static func secondary(_ scheme: ColorScheme) -> Color { SettingsStyle.secondary(scheme) }
    static func header(_ scheme: ColorScheme) -> Color { SettingsStyle.header(scheme) }
    static func hairline(_ scheme: ColorScheme) -> Color { SettingsStyle.hairline(scheme) }
    static func chip(_ scheme: ColorScheme) -> Color { AppTheme.composerControlFill(scheme) }
    static func text300(_ scheme: ColorScheme) -> Color { AppTheme.text300(scheme) }
    static func prominentFill(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentFill(scheme) }
    static func prominentLabel(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentLabel(scheme) }

    static let accent = AppTheme.claudeTerracotta

    // 参考图里圈出的四种语义色：只用于文字、小图标和状态，不做大色块。
    static func blue(_ scheme: ColorScheme) -> Color { AppTheme.pickerCheckmark(scheme) }
    static func green(_ scheme: ColorScheme) -> Color { ConnectorStyle.successInk(scheme) }
    static func amber(_ scheme: ColorScheme) -> Color { ConnectorStyle.warningInk(scheme) }
    static func rose(_ scheme: ColorScheme) -> Color { ConnectorStyle.dangerInk(scheme) }

    static func accentSoft(_ scheme: ColorScheme) -> Color {
        accent.opacity(scheme == .dark ? 0.22 : 0.10)
    }

    static let cardRadius: CGFloat = SettingsStyle.cardRadius
    static let inset: CGFloat = SettingsStyle.inset

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        SettingsStyle.text(size, weight: weight)
    }
}

// MARK: - Paper

/// 毛玻璃卡：系统材质 + 顶缘高光 + 发丝边。用于演示卡和模板卡，
/// 与纸卡形成两种材质，而不是所有卡片都一样。
struct WikiGlassCard: View {
    let scheme: ColorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
        shape
            .fill(.ultraThinMaterial)
            .overlay {
                shape
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(scheme == .dark ? 0.10 : 0.45),
                                Color.white.opacity(0.02),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.6)
            }
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.38 : 0.08),
                radius: 22,
                x: 0,
                y: 12
            )
    }
}

/// 玻璃后面的两团极淡色光；玻璃需要一点颜色可折射。
struct WikiColorWash: View {
    let scheme: ColorScheme

    var body: some View {
        ZStack {
            Circle()
                .fill(WikiStyle.accent.opacity(scheme == .dark ? 0.28 : 0.20))
                .frame(width: 190, height: 190)
                .blur(radius: 46)
                .offset(x: -84, y: -34)
            Circle()
                .fill(WikiStyle.blue(scheme).opacity(scheme == .dark ? 0.24 : 0.16))
                .frame(width: 160, height: 160)
                .blur(radius: 44)
                .offset(x: 88, y: 34)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 一张有纸纹的白卡：极淡的横线 + 双层阴影 + 发丝边。
struct WikiPaperCard: View {
    let scheme: ColorScheme
    var ruled: Bool = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
        shape
            .fill(WikiStyle.card(scheme))
            .overlay {
                if ruled {
                    WikiRuledPaper(scheme: scheme)
                        .clipShape(shape)
                }
            }
            .overlay {
                shape.strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            }
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.35 : 0.05),
                radius: 18,
                x: 0,
                y: 10
            )
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.18 : 0.03),
                radius: 1,
                x: 0,
                y: 1
            )
    }
}

/// 26pt 一行的极淡横线；用 Canvas 画，不增加视图层级。
private struct WikiRuledPaper: View {
    let scheme: ColorScheme

    var body: some View {
        Canvas { context, size in
            var path = Path()
            let spacing: CGFloat = 26
            var y = spacing
            while y < size.height {
                path.move(to: CGPoint(x: 16, y: y))
                path.addLine(to: CGPoint(x: size.width - 16, y: y))
                y += spacing
            }
            context.stroke(
                path,
                with: .color(WikiStyle.ink(scheme).opacity(0.035)),
                lineWidth: 0.5
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Folder tones

/// 只有一个色相：墨色图标 + 中性浅底。形状（tray/doc/person/link）
/// 负责区分，颜色不负责。
struct WikiFolderTone {
    let icon: String
    let color: Color
    let soft: Color
}

enum WikiFolderStyle {
    static func tone(folder: String, scheme: ColorScheme) -> WikiFolderTone {
        let name = folder.lowercased()
        if folder.contains("收件箱") || name == "raw" || name == "inbox" {
            return tone(icon: "tray", color: WikiStyle.amber(scheme), scheme: scheme)
        }
        if folder.contains("模板") || name == "templates" {
            return tone(icon: "square.on.square", color: WikiStyle.rose(scheme), scheme: scheme)
        }
        if folder.contains("关于我") || folder.contains("persona") {
            return tone(icon: "person.crop.circle", color: WikiStyle.green(scheme), scheme: scheme)
        }
        if folder.contains("随手") || folder.contains("fleeting") {
            return tone(icon: "pencil.line", color: WikiStyle.amber(scheme), scheme: scheme)
        }
        if folder.contains("附件") || name == "files" || name == "assets" {
            return tone(icon: "paperclip", color: WikiStyle.secondary(scheme), scheme: scheme)
        }
        return tone(icon: "doc.text", color: WikiStyle.blue(scheme), scheme: scheme)
    }

    static func tone(template: WikiTemplate, scheme: ColorScheme) -> WikiFolderTone {
        switch template {
        case .notes:
            return tone(icon: "doc.text", color: WikiStyle.blue(scheme), scheme: scheme)
        case .notesPersona:
            return tone(icon: "person.crop.circle", color: WikiStyle.green(scheme), scheme: scheme)
        case .knowledgeBase:
            return tone(icon: "books.vertical", color: WikiStyle.amber(scheme), scheme: scheme)
        case .empty:
            return tone(icon: "square.dashed", color: WikiStyle.secondary(scheme), scheme: scheme)
        }
    }

    private static func tone(
        icon: String,
        color: Color,
        scheme: ColorScheme
    ) -> WikiFolderTone {
        WikiFolderTone(icon: icon, color: color, soft: WikiStyle.chip(scheme))
    }
}

// MARK: - Icon tile

struct WikiIconTile: View {
    let tone: WikiFolderTone
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: tone.icon)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(tone.color)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(tone.soft)
            )
            .accessibilityHidden(true)
    }
}
