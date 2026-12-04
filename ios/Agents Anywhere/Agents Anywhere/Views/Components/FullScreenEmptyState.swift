import SwiftUI
import UIKit

/// The app-wide full-screen empty / offline state (notice redesign v1 §⑦),
/// modelled on the official 「您已离线」 page: an Anthropicon on a round
/// `composerControlFill` plate, a title, a one-line reason and an optional
/// outlined 「↻ 重试」 capsule (`CodeInlineButtonStyle`).
///
/// Not `ContentUnavailableView`: its default SF Symbol artwork and type scale
/// are not the official ones.
///
/// Inks: the title uses `AppTheme.composerRowIcon` (#52514E / #C3C2B7), the
/// closest existing token to the official title (light ~#484846, dark
/// ~#CDCDC5); the reason uses `CodePageTheme.text400Color`.
struct FullScreenEmptyState: View {
    /// An `anthropicon.*` asset name.
    let icon: String
    let title: String
    var message: String? = nil
    /// The outlined capsule's action. Nil draws no capsule.
    var onRetry: (() -> Void)? = nil
    /// The capsule's label; 「重试」 unless the caller asks for its own verb
    /// (the spent QR code asks to scan again).
    var retryTitle: String = String(localized: "重试")

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .subheadline) private var titleSize: CGFloat = 15

    /// The round plate behind the icon and the artwork inside it.
    private static let plateSide: CGFloat = 56
    private static let iconSide: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(AppTheme.composerControlFill(colorScheme))
                AnthropiconView(name: icon, size: .large)
                    .frame(width: Self.iconSide, height: Self.iconSide)
                    .foregroundStyle(AppTheme.composerRowIcon(colorScheme))
            }
            .frame(width: Self.plateSide, height: Self.plateSide)
            .padding(.bottom, 16)

            Text(title)
                .font(Font(MarkdownFontFactory.font(
                    name: CodePageTheme.sansFontName,
                    size: titleSize,
                    weight: CodePageTheme.markdownHeadingWeight)))
                .foregroundStyle(AppTheme.composerRowIcon(colorScheme))
                .multilineTextAlignment(.center)

            if let message, !message.isEmpty {
                Text(message)
                    .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .caption))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }

            if let onRetry {
                Button(action: onRetry) {
                    HStack(spacing: 4) {
                        AnthropiconView(name: "anthropicon.arrowClockwise", size: .small)
                            .frame(width: 14, height: 14)
                        Text(retryTitle)
                    }
                }
                .buttonStyle(CodeInlineButtonStyle())
                .padding(.top, 20)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension FullScreenEmptyState {
    /// The official offline page: 「您已离线」 / 「请检查您的网络连接。」.
    static func offline(onRetry: (() -> Void)? = nil) -> FullScreenEmptyState {
        FullScreenEmptyState(icon: "anthropicon.cloud",
                             title: String(localized: "您已离线"),
                             message: String(localized: "请检查您的网络连接。"),
                             onRetry: onRetry)
    }
}

#Preview("Offline — light") {
    FullScreenEmptyState.offline(onRetry: {})
        .background(CodePageTheme.pageBackgroundColor.light)
        .preferredColorScheme(.light)
}

#Preview("Offline — dark") {
    FullScreenEmptyState.offline(onRetry: {})
        .background(CodePageTheme.pageBackgroundColor.dark)
        .preferredColorScheme(.dark)
}
