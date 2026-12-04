import Observation
import SwiftUI
import UIKit

/// The bottom toast slot (notice redesign v1 §⑥, batch 1).
///
/// One transient pill in the end-of-turn Diff pill's place above the
/// composer: same `PillChrome`, ~44 pt tall, ~2 s. While a toast is up the
/// Diff pill only fades (`BottomToastYielding`), so the transcript's 52 pt
/// `turnSummaryBandInset` never changes and nothing in the timeline moves.
///
/// Every toast plays one light impact, granted by
/// `HapticGate.claimToastHaptic()` so a double post never stacks two. A
/// copy button that shows the toast therefore drops its own `.selection`;
/// when no slot is mounted (or `BottomToast.enabled` is NO) `post` returns
/// false and the caller keeps its own feedback, so no copy is ever silent.
@MainActor @Observable
final class BottomToastCenter {
    static let shared = BottomToastCenter()

    /// The toast on screen, read by every mounted `BottomToastSlot`.
    private(set) var toast: BottomToastQueue.Entry?

    @ObservationIgnored private var queue = BottomToastQueue()
    @ObservationIgnored private var hostCount = 0
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var impactGenerator: UIImpactFeedbackGenerator?

    private init() {}

    /// Shows `kind` in the bottom slot and plays its light impact.
    ///
    /// Returns false, showing nothing, when the switch is off or no chat page
    /// hosts the slot; the caller then gives its own feedback.
    @discardableResult
    func post(_ kind: BottomToastKind) -> Bool {
        guard BottomToastSettings.isEnabled, hostCount > 0 else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let result = queue.post(kind, now: now)
        toast = result.entry
        if HapticGate.claimToastHaptic(now: now) {
            impact()
        }
        if result.isNew {
            UIAccessibility.post(notification: .announcement, argument: kind.title)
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

    /// A chat page mounted / unmounted its slot.
    func attachHost() { hostCount += 1 }

    func detachHost() {
        hostCount = max(0, hostCount - 1)
        if hostCount == 0 { dismiss() }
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
        }
    }

    /// Anthropicon artwork only (redesign rule: no SF Symbols, no Lucide).
    var iconName: String {
        switch self {
        case .messageCopied, .sessionIDCopied: return "anthropicon.copy"
        }
    }
}

/// The toast itself: the shared `PillChrome` at the official ~44 pt, in the
/// same 44 pt row + 8 pt gap the Diff pill occupies (`TurnSummaryBand`).
struct BottomToastSlot: View {
    @Environment(\.colorScheme) private var colorScheme

    private var center: BottomToastCenter { .shared }

    var body: some View {
        let toast = center.toast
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
        .onAppear { center.attachHost() }
        .onDisappear { center.detachHost() }
    }

    private func pill(_ kind: BottomToastKind) -> some View {
        HStack(spacing: 6) {
            AnthropiconView(name: kind.iconName, size: .small)
                .frame(width: 16, height: 16)
            Text(kind.title)
                // Literal 15: `relativeTo: .body` already scales it with Dynamic
                // Type (a `@ScaledMetric` size here would scale it twice).
                .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                .fontWeight(CodePageTheme.toolRowFontWeight)
                .lineLimit(1)
        }
        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
        .pillChrome(minHeight: 44)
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
        let yielding = BottomToastCenter.shared.toast != nil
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
