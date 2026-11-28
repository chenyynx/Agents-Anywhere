import SwiftUI

/// Wiki 的视觉层：只使用 AA 现有 token（SettingsStyle / AppTheme /
/// ConnectorStyle），在这一层组合出纸张、卡片和少量彩色标记。
enum WikiStyle {
    static func background(_ scheme: ColorScheme) -> Color { SettingsStyle.background(scheme) }
    static func card(_ scheme: ColorScheme) -> Color { SettingsStyle.card(scheme) }
    static func ink(_ scheme: ColorScheme) -> Color { SettingsStyle.ink(scheme) }
    static func secondary(_ scheme: ColorScheme) -> Color { SettingsStyle.secondary(scheme) }
    static func header(_ scheme: ColorScheme) -> Color { SettingsStyle.header(scheme) }
    static func hairline(_ scheme: ColorScheme) -> Color { SettingsStyle.hairline(scheme) }
    static func chip(_ scheme: ColorScheme) -> Color { AppTheme.composerControlFill(scheme) }
    static func text300(_ scheme: ColorScheme) -> Color { AppTheme.text300(scheme) }
    static func success(_ scheme: ColorScheme) -> Color { ConnectorStyle.successInk(scheme) }
    static func prominentFill(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentFill(scheme) }
    static func prominentLabel(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentLabel(scheme) }

    static let accent = AppTheme.claudeTerracotta

    static func accentSoft(_ scheme: ColorScheme) -> Color {
        accent.opacity(scheme == .dark ? 0.22 : 0.10)
    }

    static func blue(_ scheme: ColorScheme) -> Color { AppTheme.pickerCheckmark(scheme) }

    static func blueSoft(_ scheme: ColorScheme) -> Color {
        blue(scheme).opacity(scheme == .dark ? 0.22 : 0.11)
    }

    static func greenSoft(_ scheme: ColorScheme) -> Color {
        success(scheme).opacity(scheme == .dark ? 0.22 : 0.11)
    }

    static func amber(_ scheme: ColorScheme) -> Color { ConnectorStyle.warningInk(scheme) }

    static func amberSoft(_ scheme: ColorScheme) -> Color {
        amber(scheme).opacity(scheme == .dark ? 0.22 : 0.14)
    }

    static let cardRadius: CGFloat = SettingsStyle.cardRadius
    static let inset: CGFloat = SettingsStyle.inset

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        SettingsStyle.text(size, weight: weight)
    }
}

// MARK: - Folder tones

/// 颜色只用来区分「这是什么区域」，不承载状态语义。
struct WikiFolderTone {
    let icon: String
    let color: Color
    let soft: Color
}

enum WikiFolderStyle {
    static func tone(folder: String, scheme: ColorScheme) -> WikiFolderTone {
        let name = folder.lowercased()
        if folder.contains("收件箱") || name == "raw" || name == "inbox" {
            return WikiFolderTone(icon: "tray", color: WikiStyle.accent, soft: WikiStyle.accentSoft(scheme))
        }
        if folder.contains("模板") || name == "templates" {
            return WikiFolderTone(icon: "square.on.square", color: WikiStyle.success(scheme), soft: WikiStyle.greenSoft(scheme))
        }
        if folder.contains("关于我") || folder.contains("persona") {
            return WikiFolderTone(icon: "person.crop.circle", color: WikiStyle.blue(scheme), soft: WikiStyle.blueSoft(scheme))
        }
        if folder.contains("文献") || folder.contains("永久") || folder.contains("笔记") || name == "notes" {
            return WikiFolderTone(icon: "doc.text", color: WikiStyle.blue(scheme), soft: WikiStyle.blueSoft(scheme))
        }
        if folder.contains("随手") || folder.contains("fleeting") {
            return WikiFolderTone(icon: "pencil.line", color: WikiStyle.amber(scheme), soft: WikiStyle.amberSoft(scheme))
        }
        return WikiFolderTone(icon: "folder", color: WikiStyle.secondary(scheme), soft: WikiStyle.chip(scheme))
    }

    static func tone(template: WikiTemplate, scheme: ColorScheme) -> WikiFolderTone {
        switch template {
        case .notes:
            return WikiFolderTone(icon: "doc.text", color: WikiStyle.ink(scheme), soft: WikiStyle.chip(scheme))
        case .notesPersona:
            return WikiFolderTone(icon: "person.crop.circle", color: WikiStyle.accent, soft: WikiStyle.accentSoft(scheme))
        case .knowledgeBase:
            return WikiFolderTone(icon: "books.vertical", color: WikiStyle.blue(scheme), soft: WikiStyle.blueSoft(scheme))
        case .empty:
            return WikiFolderTone(icon: "square.dashed", color: WikiStyle.secondary(scheme), soft: WikiStyle.chip(scheme))
        }
    }
}

// MARK: - Icon tile

/// 设置页式的图标方：彩色底 + 同色图标，给列表一点颜色但不出格。
struct WikiIconTile: View {
    let tone: WikiFolderTone
    var size: CGFloat = 30
    /// Solid tiles are for hero/feature moments; lists stay on the soft tint.
    var solid: Bool = false

    var body: some View {
        Image(systemName: tone.icon)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(solid ? Color.white : tone.color)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(solid ? tone.color : tone.soft)
            )
            .accessibilityHidden(true)
    }
}
