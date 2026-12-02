import Foundation

/// What a hosted row's geometry report (official `rowMeasured`) does while
/// the page is suspended under a drawer/tab transition.
///
/// Before b1926 such a report was dropped. SwiftUI's `onGeometryChange` fires
/// once for the initial layout and then only on change, so the first
/// measurement of every row a cached open mounted under the closing drawer
/// was lost. The row kept its structural seed until the settle ladder's
/// one-shot fallback fit (or a reconfigure) corrected it after the drawer
/// settled — on a page pinned to the bottom a 1 pt correction of a visible
/// row then moved the whole visible transcript by 1 pt in one frame, about
/// 0.25 s after the page was revealed (pp 2026-12-03, every cached open).
///
/// Enabled, a suspended report is parked instead. While the page is still on
/// its first paint under the transition (nothing on it has been read yet)
/// the parked reports land on the next turn of the run loop, inside the
/// driver's instant-landing write, so the correction rides the drawer's
/// motion instead of a still page; any report parked later lands with the
/// parked window when the transition ends, in the same write.
/// Kill switch: `defaults write <bundle> TimelineSuspendedHeightLanding.enabled -bool NO`
/// restores the drop.
nonisolated enum TimelineSuspendedHeightReport {
    enum Action: Equatable {
        /// Not suspended: the existing changed-only path.
        case apply
        /// Pre-b1926 behaviour (switch off).
        case drop
        /// Keep the newest value until the transition ends.
        case park
        /// Keep it and land it on the next run-loop turn.
        case parkAndLandSoon
    }

    static func action(navigationSuspended: Bool, enabled: Bool,
                       firstPaintUnderTransition: Bool) -> Action {
        guard navigationSuspended else { return .apply }
        guard enabled else { return .drop }
        return firstPaintUnderTransition ? .parkAndLandSoon : .park
    }
}

nonisolated enum TimelineSuspendedHeightLanding {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "TimelineSuspendedHeightLanding.enabled") as? Bool ?? true
    }
}
