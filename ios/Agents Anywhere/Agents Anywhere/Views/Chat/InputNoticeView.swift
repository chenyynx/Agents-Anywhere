import SwiftUI

/// The composer's single notice (notice redesign v1 §④, batch 2): the
/// official floating `PillChrome` capsule — the Diff pill's fill, hairline
/// and shadow at the notice size — with the tier glyph, a one-line title and
/// reason, an optional action and X. No expandable card: the official
/// exception notice is the capsule alone (pp 2026-12-05). The model is
/// `InputNotice` / `InputNoticeSlot`; this view only draws one notice and
/// reports taps.
///
/// Every appearance plays one warning notification haptic, claimed through
/// `HapticGate.claimPopupHaptic()` (one cue per popup window across every
/// slot, toast and alert) and skipped right after the user's own gesture:
/// closing a notice notes a user action, so the notice it reveals does not
/// buzz under the finger.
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

    var body: some View {
        // The official exception notice is the floating `PillChrome`
        // capsule (the Diff pill's hairline/shadow at a smaller size); it
        // expands in place. The restored-draft failure is the white card.
        Group {
            if notice.kind == .sendRejected {
                sendFailureCard
            } else if isExpanded && notice.isExpandable {
                expandedCapsule
            } else {
                collapsedContent
                    .pillChrome()
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .onAppear { hapticTick += 1 }
        .onChange(of: notice.id) { _, _ in
            // A different notice taking the slot is a new popup.
            isExpanded = false
            hapticTick += 1
        }
        .sensoryFeedback(.warning, trigger: hapticTick) { _, _ in
            // A success routed here only because the bottom toast is off is
            // information, not an input error (the old success toast did not
            // buzz).
            guard !InputNoticeSources.isSilentSuccess(notice.id) else { return false }
            return HapticGate.statusAllowed() && HapticGate.claimPopupHaptic()
        }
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
                    Text(capsuleText)
                        .font(titleFont(weight: 400))
                        // The capsule reads primary ink; the coloured glyph
                        // carries the tier.
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if notice.isExpandable {
                        AnthropiconView(name: "anthropicon.caretRight", size: .small)
                            .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!notice.isExpandable)
            .accessibilityHint(notice.isExpandable ? String(localized: "展开提示详情") : "")
            if let action = notice.action {
                Button(action.title) { onAction(action) }
                    .buttonStyle(CodeInlineButtonStyle(size: .small, isLoading: isActionRunning))
                    .disabled(isActionRunning)
            }
            dismissButton
        }
    }

    /// The hairline capsule opened in place: title + the full reason, still a
    /// `PillChrome` capsule, not the old red card (pp 2026-12-05).
    private var expandedCapsule: some View {
        HStack(alignment: .top, spacing: 8) {
            glyph
            VStack(alignment: .leading, spacing: 4) {
                Button { isExpanded = false } label: {
                    Text(notice.title)
                        .font(titleFont(weight: CodePageTheme.markdownHeadingWeight))
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "收起提示详情"))
                Text(notice.detail)
                    .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let action = notice.action {
                    Button(action.title) { onAction(action) }
                        .buttonStyle(CodeInlineButtonStyle(size: .small, isLoading: isActionRunning))
                        .disabled(isActionRunning)
                }
            }
            .frame(maxWidth: 320, alignment: .leading)
            dismissButton
        }
        .pillChrome()
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// One line, like the official sentence: the title, then the reason.
    private var capsuleText: String {
        let title = notice.title
        let detail = notice.detail
        guard !detail.isEmpty, !title.contains(detail) else { return title }
        let endsSentence = title.hasSuffix("。") || title.hasSuffix("！")
            || title.hasSuffix("？") || title.hasSuffix(".")
        return title + (endsSentence ? "" : "。") + detail
    }

    /// The official restored-draft notice: a white rounded card with the
    /// warning glyph and the message, not the capsule used for connection
    /// notices (pp 2026-12-05).
    private var sendFailureCard: some View {
        HStack(alignment: .top, spacing: 8) {
            glyph
            Text(notice.detail.isEmpty ? notice.title : notice.detail)
                .font(titleFont(weight: 400))
                .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 300, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(PillChrome.surfaceFill(colorScheme))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(PillChrome.hairlineColor(colorScheme),
                              lineWidth: 1 / max(displayScale, 1))
        }
        .shadow(color: PillChrome.shadowColor(colorScheme), radius: 4, y: 1)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder private var dismissButton: some View {
        if notice.isDismissible, let onDismiss {
            Button {
                // The user's own gesture: the notice revealed underneath must
                // not buzz in the same moment.
                HapticGate.noteUserAction()
                onDismiss()
            } label: {
                AnthropiconView(name: "anthropicon.x", size: .medium)
                    .foregroundStyle(detailColor)
                    .frame(width: 32, height: 32)
                    // 44 pt hit area without growing the notice row: pad, take
                    // the shape, then give the layout back.
                    .padding(6)
                    .contentShape(Rectangle())
                    .padding(-6)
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

    // MARK: Tokens

    private func titleFont(weight: CGFloat) -> Font {
        Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: titleSize, weight: weight))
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
        case .networkOffline, .deviceOffline: "anthropicon.cloud"
        case .needsSignIn: "anthropicon.lockShield"
        case .rateLimited: "anthropicon.clock"
        case .needsUpgrade, .unsavedWork, .notification: "anthropicon.info"
        }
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
    /// The sheets keep 16; the chat page aligns the notice with its composer.
    var horizontalInset: CGFloat = 16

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
                        .padding(.horizontal, horizontalInset)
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
