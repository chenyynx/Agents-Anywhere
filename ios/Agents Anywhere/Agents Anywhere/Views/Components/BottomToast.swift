import Observation
import SwiftUI
import UIKit

/// The bottom toast slot (notice redesign v1 §⑥, batch 1).
///
/// One transient pill in the end-of-turn Diff pill's place above the
/// composer: same `PillChrome`, ~44 pt tall, ~2 s (4 s when it carries a
/// sentence). While a toast is up the
/// Diff pill only fades (`BottomToastYielding`); the 52 pt
/// `turnSummaryBandInset` stays reserved, and the page reserves it for a
/// toast too when no Diff pill exists, so the floating row never covers the
/// last transcript row (pp 2026-12-05: the compaction divider's label was
/// hidden behind the toast).
///
/// Every toast plays one light impact, granted by
/// `HapticGate.claimToastHaptic()` so a double post never stacks two. A
/// copy button that shows the toast therefore drops its own `.selection`;
/// when no slot is mounted (or `BottomToast.enabled` is NO) `post` returns
/// false and the caller keeps its own feedback, so no copy is ever silent.
///
/// Scoped hosts: a `NoticeRouter` screen (a sheet, a Wiki page, the login
/// form) has no chat page under it that the user can see, so it mounts its
/// own `BottomToastSlot(host:)` and posts with that id. A scoped toast is
/// drawn only by its own slot and never fades the Diff pill; the chat
/// page's slots (host nil) draw only unscoped toasts.
@MainActor @Observable
final class BottomToastCenter {
    static let shared = BottomToastCenter()

    /// The toast on screen, read by every mounted `BottomToastSlot`.
    private(set) var toast: BottomToastQueue.Entry?

    @ObservationIgnored private var queue = BottomToastQueue()
    @ObservationIgnored private var hostCount = 0
    @ObservationIgnored private var scopedHostCounts: [String: Int] = [:]
    /// Scoped slots whose spot is scrolled out of view: a toast posted there
    /// would be unseen, so `post` refuses it and the router keeps its alert.
    @ObservationIgnored private var hiddenScopedHosts: Set<String> = []
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var impactGenerator: UIImpactFeedbackGenerator?

    private init() {}

    /// Shows `kind` in the bottom slot and plays its light impact.
    ///
    /// Returns false, showing nothing, when the switch is off or no slot for
    /// `host` is mounted (nil: a chat page's slot); the caller then gives its
    /// own feedback.
    @discardableResult
    func post(_ kind: BottomToastKind, host: String? = nil) -> Bool {
        guard BottomToastSettings.isEnabled, isHosted(host) else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let result = queue.post(kind, host: host, now: now)
        toast = result.entry
        if HapticGate.claimToastHaptic(now: now) {
            impact()
        }
        if result.isNew {
            UIAccessibility.post(notification: .announcement, argument: kind.announcement)
        }
        scheduleExpiry(result.entry, after: result.entry.expiresAt - now)
        return true
    }

    func dismiss() {
        expiryTask?.cancel()
        expiryTask = nil
        queue.dismiss()
        toast = nil
    }

    /// A slot mounted / unmounted: nil for a chat page's shared slot, an id
    /// for a scoped `NoticeRouter` slot.
    func attachHost(_ host: String? = nil) {
        if let host {
            scopedHostCounts[host, default: 0] += 1
        } else {
            hostCount += 1
        }
    }

    func detachHost(_ host: String? = nil) {
        if let host {
            let remaining = max(0, scopedHostCounts[host, default: 0] - 1)
            scopedHostCounts[host] = remaining == 0 ? nil : remaining
            guard remaining == 0 else { return }
            hiddenScopedHosts.remove(host)
        } else {
            hostCount = max(0, hostCount - 1)
            guard hostCount == 0 else { return }
        }
        // The last slot that could draw this toast left: drop it.
        if queue.dismiss(host: host) {
            expiryTask?.cancel()
            expiryTask = nil
            toast = nil
        }
    }

    /// A scoped slot reports whether its spot is on screen (it sits at the
    /// bottom of its host's content, which may be a long scrolled list).
    func setHostVisible(_ host: String, _ visible: Bool) {
        if visible {
            hiddenScopedHosts.remove(host)
        } else {
            hiddenScopedHosts.insert(host)
        }
    }

    private func isHosted(_ host: String?) -> Bool {
        guard let host else { return hostCount > 0 }
        return scopedHostCounts[host, default: 0] > 0 && !hiddenScopedHosts.contains(host)
    }

    private func impact() {
        let generator = impactGenerator ?? UIImpactFeedbackGenerator(style: .light)
        impactGenerator = generator
        generator.impactOccurred()
    }

    /// Clears `entry` once its time is up.
    ///
    /// `Task.sleep(for:)` runs on `ContinuousClock`, which keeps counting
    /// while the device sleeps; `systemUptime` (the queue's clock) does not.
    /// After a device sleep inside the window the task can wake with uptime
    /// still short of `expiresAt`, so an uptime-only check would leave the
    /// toast (and the faded Diff pill) stuck. The task has by then waited at
    /// least the full window in real time, so it clears the entry it
    /// scheduled whenever that entry is still the one on screen. A repost
    /// cancels this task and schedules its own, and a replacement or dismiss
    /// changes `current`, so a newer toast is never cut short.
    private func scheduleExpiry(_ entry: BottomToastQueue.Entry, after delay: TimeInterval) {
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, delay)))
            } catch {
                return
            }
            guard let self else { return }
            // Normal path: the uptime deadline has passed (the small slack
            // absorbs a wake a hair early). Fallback: uptime lagged across a
            // device sleep, but the entry this task scheduled is still up, so
            // clear it anyway. Anything else is a newer toast with its own
            // task; leave it alone.
            let now = ProcessInfo.processInfo.systemUptime + 0.05
            if self.queue.expire(now: now) || self.queue.clear(ifCurrent: entry) {
                self.toast = nil
            }
        }
    }
}

extension BottomToastKind {
    var title: String {
        switch self {
        case .messageCopied: return String(localized: "已复制消息")
        case .sessionIDCopied: return String(localized: "已复制会话 ID")
        case .commandSucceeded(let title, _), .notice(let title, _, _): return title
        }
    }

    /// The optional second line (13 pt, secondary ink).
    var detail: String? {
        switch self {
        case .messageCopied, .sessionIDCopied: return nil
        case .commandSucceeded(_, let detail), .notice(_, let detail, _):
            guard let detail, !detail.isEmpty else { return nil }
            return detail
        }
    }

    /// What VoiceOver reads when the toast appears.
    var announcement: String {
        guard let detail else { return title }
        return title + "\n" + detail
    }

    /// Anthropicon artwork only (redesign rule: no SF Symbols, no Lucide).
    var iconName: String {
        switch self {
        case .messageCopied, .sessionIDCopied: return "anthropicon.copy"
        case .commandSucceeded: return "anthropicon.check"
        case .notice(_, _, let isFailure): return isFailure ? "anthropicon.warning" : "anthropicon.check"
        }
    }
}

/// The toast itself: the shared `PillChrome` at the official ~44 pt, in the
/// same 44 pt row + 8 pt gap the Diff pill occupies (`TurnSummaryBand`).
struct BottomToastSlot: View {
    /// Nil: the chat page's shared slot. An id: a `NoticeRouter` screen's own
    /// slot, which draws only the toasts posted for it.
    var host: String? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var center: BottomToastCenter { .shared }

    var body: some View {
        let toast = center.toast.flatMap { $0.host == host ? $0 : nil }
        ZStack {
            if let toast {
                pill(toast.kind)
                    .id(toast.serial)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(minHeight: 44)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        // The toast is information only; touches fall through to the
        // transcript (and the faded Diff pill is not tappable either).
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: toast?.serial)
        .onAppear { center.attachHost(host) }
        .onDisappear { center.detachHost(host) }
    }

    private func pill(_ kind: BottomToastKind) -> some View {
        HStack(spacing: 6) {
            AnthropiconView(name: kind.iconName, size: .small)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title)
                    // Official toast type: 13 pt. Measured on pp's 3x captures
                    // (2026-12-05, same phone, 1 min apart): the official
                    // 「操作未成功。请重试。」capsule's glyphs advance 33 px and
                    // carry 30 px ink; our 15 pt renders 39 px / 36 px in the
                    // same 130 px (44 pt) capsule. The capsule height matches
                    // the official capture; the type did not, so it drops to
                    // the official 13 pt.
                    .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .body))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .lineLimit(kind.carriesText ? 2 : 1)
                if let detail = kind.detail {
                    Text(detail)
                        .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
                        .fontWeight(CodePageTheme.toolRowFontWeight)
                        .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                        .lineLimit(3)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
        .pillChrome(minHeight: 44)
        // A sentence-carrying toast must not run edge to edge.
        .padding(.horizontal, kind.carriesText ? 16 : 0)
        .accessibilityElement(children: .combine)
    }
}

/// Wraps the Diff pill so it fades — opacity only, layout untouched — while a
/// toast holds the shared slot. Its own body reads the toast, so a toast
/// never re-evaluates the chat page.
struct BottomToastYielding<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        // Only the chat page's own toasts take the Diff pill's place; a
        // scoped toast is drawn over another screen.
        let yielding = BottomToastCenter.shared.toast.map { $0.host == nil } ?? false
        content
            .opacity(yielding ? 0 : 1)
            .allowsHitTesting(!yielding)
            .accessibilityHidden(yielding)
            .animation(.easeInOut(duration: 0.2), value: yielding)
    }
}

#Preview("Bottom toast") {
    VStack {
        Spacer()
        HStack(spacing: 6) {
            AnthropiconView(name: BottomToastKind.messageCopied.iconName, size: .small)
                .frame(width: 16, height: 16)
            Text(BottomToastKind.messageCopied.title)
                .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
        }
        .pillChrome(minHeight: 44)
        .padding(.bottom, 8)
    }
    .frame(maxWidth: .infinity)
    .background(CodePageTheme.pageBackgroundColor.light)
}
