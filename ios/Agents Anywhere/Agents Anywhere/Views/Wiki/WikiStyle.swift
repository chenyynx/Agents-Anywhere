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

    /// 路径、序号、计数用等宽字体：它们本来就是文件系统里的字。
    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// 文件夹插画的纸色：比卡片底暖一点，和白色纸页分开。
    static func folderPaper(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.07)
            : Color(red: 0.961, green: 0.937, blue: 0.890)
    }

    /// 文件夹前片的深一号纸色。
    static func folderPaperDeep(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.11)
            : Color(red: 0.929, green: 0.894, blue: 0.820)
    }

    /// 纸页折角的背面。
    static func foldPaper(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.05)
            : Color(red: 0.965, green: 0.957, blue: 0.941)
    }

    /// 插画线条：比正文淡，像铅笔稿。
    static func inkLine(_ scheme: ColorScheme) -> Color {
        ink(scheme).opacity(scheme == .dark ? 0.5 : 0.32)
    }

    /// 文件夹后片的纸面：左上受光，右下略深。
    static func folderGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: [folderPaper(scheme), folderPaperDeep(scheme)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// 白纸卡的面：受光方向与文件夹一致，颜色是中性的纸白/深灰，
    /// 不偏黄；质感交给纸纹、上沿受光和两层投影。
    static func paperGradient(_ scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [Color.white.opacity(0.10), Color.white.opacity(0.045)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        return LinearGradient(
            colors: [Color.white, Color(red: 0.976, green: 0.973, blue: 0.965)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// 文件夹前片：上沿受光、向下略深。
    static func folderFrontGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: [folderPaper(scheme), folderPaperDeep(scheme)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 真实的卡片边框：和代码块同一条发丝线（#D5D5D1 / 1 物理像素）。
    static func cardBorder(_ scheme: ColorScheme) -> Color {
        ChatPalette.codeCardBorder.color
    }
}

// MARK: - Paper

/// 整页纸：笔记页/编辑页铺满屏幕的那一张，不带圆角、不带阴影。
/// 与 `WikiPaperCard` 用同一套纸色、纸纹和横线，只是不再是一张浮在页面上的卡。
struct WikiPaperPage: View {
    let scheme: ColorScheme
    var ruled: Bool = true

    var body: some View {
        ZStack {
            WikiStyle.card(scheme)
            WikiPaperGrain(scheme: scheme, seed: 23)
            if ruled {
                WikiRuledPaper(scheme: scheme)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 一张有纸纹的白卡：极淡的横线 + 双层阴影 + 发丝边。
struct WikiPaperCard: View {
    let scheme: ColorScheme
    var ruled: Bool = true
    /// 纸纹只给单页（笔记/编辑器）；长列表不铺，避免 Canvas 随内容无限变大。
    var grain: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
        shape
            .fill(WikiStyle.card(scheme))
            .overlay {
                if grain {
                    WikiPaperGrain(scheme: scheme, seed: 7)
                        .clipShape(shape)
                }
            }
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
