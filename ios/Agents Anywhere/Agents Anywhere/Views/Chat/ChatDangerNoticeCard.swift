import SwiftUI
import UIKit

/// The danger notice card (notice redesign v1 §②), modelled on the official
/// 「无法加载此连接器」 card: a leading `anthropicon.warning`, a bold title, the
/// reason under it and an optional trailing 「↻ 重试」 capsule.
///
/// Geometry is the neutral notice card's (`ChatInterruptedNoticeCard`): 12 pt
/// continuous corners, a 1/displayScale hairline, 12 pt horizontal / 10 pt
/// vertical padding, a 20 pt icon slot and an 8 pt gap. Ink (title, reason,
/// icon) is `CodePageTheme.failureGlyphFailedColor`; the fill is
/// `AppTheme.dangerNoticeFill`. Fonts: Anthropic Sans 15 / 550 for the title
/// (`markdownHeadingWeight`), 13 / `toolRowFontWeight` for the reason.
struct ChatDangerNoticeCard: View {
    let title: String
    var message: String? = nil
    /// The trailing 「重试」 capsule's action. Nil draws no capsule.
    var onRetry: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .subheadline) private var titleSize: CGFloat = 15

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            AnthropiconView(name: CodePageTheme.failureGlyphAssetName,
                            size: CodePageTheme.failureGlyphSize)
                .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Font(MarkdownFontFactory.font(
                        name: CodePageTheme.sansFontName,
                        size: titleSize,
                        weight: CodePageTheme.markdownHeadingWeight)))
                    .fixedSize(horizontal: false, vertical: true)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.custom(CodePageTheme.sansFontName,
                                      size: 13,
                                      relativeTo: .caption))
                        .fontWeight(CodePageTheme.toolRowFontWeight)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onRetry {
                NoticeRetryButton(action: onRetry)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .foregroundStyle(CodePageTheme.failureGlyphFailedColor.resolved(for: colorScheme))
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(AppTheme.dangerNoticeFill(colorScheme))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ChatInterruptedNoticeCard.border(colorScheme),
                                  lineWidth: 1 / displayScale)
            }
        }
        // `.combine` folds a Button into the summary and VoiceOver can no
        // longer reach it; with a Retry capsule keep the children (`.contain`)
        // so 「重试」 stays its own element.
        .accessibilityElement(children: onRetry == nil ? .combine : .contain)
    }
}

#Preview("Danger notice — light") {
    VStack(spacing: 12) {
        ChatDangerNoticeCard(title: "无法加载此连接器",
                             message: "连接器服务暂时不可用。",
                             onRetry: {})
        ChatDangerNoticeCard(title: "无法加载完整文件。")
    }
    .padding(16)
    .background(CodePageTheme.pageBackgroundColor.light)
    .preferredColorScheme(.light)
}

#Preview("Danger notice — dark") {
    VStack(spacing: 12) {
        ChatDangerNoticeCard(title: "无法加载此连接器",
                             message: "连接器服务暂时不可用。",
                             onRetry: {})
    }
    .padding(16)
    .background(CodePageTheme.pageBackgroundColor.dark)
    .preferredColorScheme(.dark)
}
