import SwiftUI

/// The composer's single notice (notice redesign v1 §④, batch 2): one line
/// above the input that opens into a card, after the official
/// `InputNotice` (standard / warning / danger, optional dismiss X, optional
/// action). The model is `InputNotice` / `InputNoticeSlot`; this view only
/// draws one notice and reports taps.
///
/// Skins (handoff token table):
/// - standard: `AppTheme.composerControlFill` card, `composerControlGlyph`
///   title, `CodePageTheme.text400Color` detail, `composerRowIcon` glyph;
/// - warning: no fill, `CodeAttachmentHairline` outline, glyph only in
///   `CodePageTheme.failureGlyphPartialColor`;
/// - danger: title, detail and glyph in `CodePageTheme.failureGlyphFailedColor`
///   on the standard fill. Batch 1 adds `AppTheme.dangerNoticeFill`; the
///   integration pass swaps it in here once both batches are on core.
///
/// Type: Anthropic Sans 15 / 550 title, 13 / 400 detail. Collapsed it reads
/// 「标题… ›」 on one line; expanded it shows the bold title, the detail and
/// an optional full-width outlined capsule (`CodeInlineButtonStyle`), like the
/// official usage card. Every appearance plays a warning notification
/// haptic, gated by `HapticGate.statusAllowed()` so it never collides with a
/// user-gesture cue.
struct InputNoticeView: View {
    let notice: InputNotice
    var isActionRunning = false
    var onAction: (InputNoticeAction) -> Void = { _ in }
    /// Nil hides the X even for a dismissible notice.
    var onDismiss: (() -> Void)?

    @State private var isExpanded = false
    @State private var hapticTick = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .callout) private var titleSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var detailSize: CGFloat = 13

    private static let cornerRadius: CGFloat = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isExpanded && notice.isExpandable { expandedContent } else { collapsedContent }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { chrome }
        .animation(.snappy(duration: 0.2), value: isExpanded)
        .onAppear { hapticTick += 1 }
        .onChange(of: notice.id) { _, _ in
            // A different notice taking the slot is a new popup.
            isExpanded = false
            hapticTick += 1
        }
        .sensoryFeedback(.warning, trigger: hapticTick) { _, _ in HapticGate.statusAllowed() }
        .accessibilityIdentifier("chat.inputNotice")
    }

    // MARK: Layout

    private var collapsedContent: some View {
        HStack(spacing: 8) {
            glyph
            Button {
                guard notice.isExpandable else { return }
                isExpanded = true
            } label: {
                HStack(spacing: 4) {
                    Text(notice.title)
                        .font(titleFont(weight: 400))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if notice.isExpandable {
                        AnthropiconView(name: "anthropicon.caretRight", size: .small)
                            .foregroundStyle(detailColor)
                    }
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(notice.isExpandable ? String(localized: "展开提示详情") : "")
            Spacer(minLength: 0)
            if let action = notice.action {
                Button(action.title) { onAction(action) }
                    .buttonStyle(CodeInlineButtonStyle(size: .small, isLoading: isActionRunning))
                    .disabled(isActionRunning)
            }
            dismissButton
        }
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                glyph
                Button { isExpanded = false } label: {
                    Text(notice.title)
                        .font(titleFont(weight: CodePageTheme.markdownHeadingWeight))
                        .foregroundStyle(titleColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "收起提示详情"))
                dismissButton
            }
            Text(notice.detail)
                .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: detailSize, weight: 400)))
                .foregroundStyle(detailColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 28)
                .textSelection(.enabled)
            if let action = notice.action {
                Button { onAction(action) } label: {
                    Text(action.title).frame(maxWidth: .infinity)
                }
                .buttonStyle(CodeInlineButtonStyle(size: .regular, isLoading: isActionRunning))
                .disabled(isActionRunning)
                .padding(.top, 6)
            }
        }
    }

    @ViewBuilder private var dismissButton: some View {
        if notice.isDismissible, let onDismiss {
            Button(action: onDismiss) {
                InputNoticeDismissGlyph()
                    .stroke(detailColor, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                    .frame(width: 11, height: 11)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "关闭此提示"))
        }
    }

    /// The kind's Anthropicon in a 20 pt slot. Icons without an extent in
    /// `AnthropiconAssets.table` are pinned to 16 pt so they cannot grow to
    /// the slot.
    private var glyph: some View {
        let name = notice.kind.glyphName
        return Group {
            if AnthropiconAssets.pointSize(name, .medium) != nil {
                AnthropiconView(name: name, size: .medium)
            } else {
                AnthropiconView(name: name, size: .medium).frame(width: 16, height: 16)
            }
        }
        .foregroundStyle(glyphColor)
        .frame(width: 20, height: 24)
    }

    @ViewBuilder private var chrome: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        switch notice.tier {
        case .standard, .danger:
            shape.fill(AppTheme.composerControlFill(colorScheme))
        case .warning:
            shape.strokeBorder(CodeAttachmentHairline.color.resolved(for: colorScheme), lineWidth: 1 / displayScale)
        }
    }

    // MARK: Tokens

    private func titleFont(weight: CGFloat) -> Font {
        Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: titleSize, weight: weight))
    }

    private var titleColor: Color {
        notice.tier == .danger
            ? CodePageTheme.failureGlyphFailedColor.resolved(for: colorScheme)
            : AppTheme.composerControlGlyph(colorScheme)
    }

    private var detailColor: Color {
        notice.tier == .danger
            ? CodePageTheme.failureGlyphFailedColor.resolved(for: colorScheme)
            : CodePageTheme.text400Color.resolved(for: colorScheme)
    }

    private var glyphColor: Color {
        switch notice.tier {
        case .standard: AppTheme.composerRowIcon(colorScheme)
        case .warning: CodePageTheme.failureGlyphPartialColor.resolved(for: colorScheme)
        case .danger: CodePageTheme.failureGlyphFailedColor.resolved(for: colorScheme)
        }
    }
}

extension InputNoticeKind {
    /// The Anthropicon each kind leads with (handoff icon set: cloud / info /
    /// warning, plus the shipped clock and lockShield).
    var glyphName: String {
        switch self {
        case .sessionFailure, .sendRejected, .commandFailed, .general: "anthropicon.warning"
        case .deviceOffline: "anthropicon.cloud"
        case .needsSignIn: "anthropicon.lockShield"
        case .rateLimited: "anthropicon.clock"
        case .needsUpgrade, .unsavedWork, .notification: "anthropicon.info"
        }
    }
}

/// Stand-in for the official dismiss glyph. The official `InputNotice` uses
/// `DismissXButton(.plain)` with Anthropicon `x` (R24
/// `dismiss-x-button.md`: two round-capped diagonals, ~11 pt at the medium
/// facet, ~1 pt stroke), but `anthropicon.x.imageset` is not in the app's
/// asset catalog yet. Replace this shape with
/// `AnthropiconView(name: "anthropicon.x", size: .medium)` once the asset is
/// imported (R24 `asset-extraction.md` §2.2 has the extraction steps).
private struct InputNoticeDismissGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}

/// Drop-in successor of `ChatErrorToasts` for a `ChatToastStore`: the same
/// inputs, but it shows only the store's highest-priority notice as one
/// `InputNoticeView` (notice redesign v1 §④) instead of the 136–220 pt paged
/// toast carousel. `extra` carries direct facts with no toast (device
/// offline, unsaved work).
///
/// Closing a notice closes it in the slot and in the store (so a store
/// source behaves exactly as the old X did) and then runs `onDismiss`, which
/// is where a notification's acknowledgement is persisted.
///
/// Kill switch: `defaults write <bundle> InputNoticeSlot.enabled -bool NO`
/// draws the old `ChatErrorToasts` again.
struct ChatToastNoticeSlot: View {
    let store: ChatToastStore
    let isRetrying: Bool
    let onRetry: (String) async -> Void
    var extra: [InputNotice] = []
    var onDismiss: (String) -> Void = { _ in }

    @State private var slot = InputNoticeSlot()

    var body: some View {
        if InputNoticeSlotSettings.enabled {
            let candidates = InputNoticeSources.candidates(store: store, extra: extra)
            // A real container (not Group), so the prune below still runs
            // while no notice is shown.
            VStack(spacing: 0) {
                if let notice = slot.current(from: candidates) {
                    InputNoticeView(
                        notice: notice,
                        isActionRunning: isRetrying,
                        onAction: { _ in Task { await onRetry(notice.id) } },
                        onDismiss: { dismiss(notice) })
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 10)
                        .frame(maxWidth: ChatControlMetrics.maximumContentWidth)
                        .transition(.opacity)
                }
            }
            .onChange(of: candidates.map(\.dismissalKey)) { _, _ in
                slot.prune(keeping: InputNoticeSources.candidates(store: store, extra: extra))
            }
        } else {
            ChatErrorToasts(store: store, isRetrying: isRetrying, onRetry: onRetry, onDismiss: onDismiss)
        }
    }

    private func dismiss(_ notice: InputNotice) {
        slot.dismiss(notice)
        if store.items.contains(where: { $0.id == notice.id }) { store.dismiss(notice.id) }
        onDismiss(notice.id)
    }
}

#Preview("InputNotice") {
    VStack(spacing: 12) {
        InputNoticeView(notice: InputNotice(
            id: "session", kind: .sessionFailure, tier: .danger,
            title: "网络已断开", detail: "会话连接中断，恢复网络后点重试重新读取状态。",
            action: .retry, isDismissible: true), onDismiss: {})
        InputNoticeView(notice: InputNoticeSources.deviceOffline(deviceName: "MacBook Pro"), onDismiss: {})
        InputNoticeView(notice: InputNotice(
            id: "notif:demo", kind: .notification, tier: .standard,
            title: "切换已延后", detail: "当前回合结束后再切换模型。",
            action: nil, isDismissible: true), onDismiss: {})
        InputNoticeView(notice: InputNotice(
            id: "upgrade", kind: .needsUpgrade, tier: .standard,
            title: "需要更新应用", detail: "", action: nil, isDismissible: false))
    }
    .padding(16)
}
