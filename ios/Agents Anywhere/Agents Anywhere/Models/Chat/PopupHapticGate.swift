import Foundation

/// Decides whether a popup (alert, dialog, notice) plays its cue.
///
/// Every popup vibrates (user rule, 2026-12-05). A popup answers the user's
/// own step, so a granted cue claims the engine through
/// `HapticGate.noteUserAction` and passive status cues stay out of its slot.
/// A presentation binding that flips twice in a frame, or one alert that
/// replaces another, reads as one popup and buzzes once.
@MainActor
enum PopupHapticGate {
    /// How long one popup keeps a second popup cue out.
    static let window: TimeInterval = 0.3

    private static var lastPopupAt: TimeInterval?

    /// Call when a popup is about to appear; play its cue only on true.
    static func claim(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let lastPopupAt, now - lastPopupAt < window { return false }
        lastPopupAt = now
        HapticGate.noteUserAction(now: now)
        return true
    }

    /// Test hook: clears the window so suites do not leak into each other.
    static func reset() {
        lastPopupAt = nil
    }
}
