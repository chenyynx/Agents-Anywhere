import Foundation

/// Serializes haptics that would otherwise collide on the Taptic Engine.
///
/// iOS plays one feedback at a time; two `.sensoryFeedback` modifiers firing
/// in the same moment swallow one of them. Direct manipulation (the drawer's
/// open/close cue) is the user's own action and owns the engine for a short
/// window; passive status cues (a turn phase change, a turn completion) stay
/// silent during it instead of fighting for the slot.
///
/// Foreground cues — the bottom toast's light impact and every popup's cue
/// (alerts, dialogs, the composer notice, the pending-send stack) — share one
/// last-cue time, so a toast and a popup posted together play one cue, not
/// two that iOS would swallow or merge. A toast stays out of the 0.15 s after
/// any foreground cue, a popup out of the 0.3 s after one.
@MainActor
enum HapticGate {
    /// How long a user-action haptic keeps passive cues out. iOS merges
    /// impacts fired within roughly 0.1 s; 0.15 s leaves the drawer's 0.2 s
    /// spring one clear slot. Also the toast's dedupe window.
    static let userActionWindow: TimeInterval = 0.15
    /// How long a foreground cue keeps a popup's cue out. A presentation
    /// binding that flips twice in a frame, or one alert replacing another,
    /// reads as one popup and buzzes once.
    static let popupWindow: TimeInterval = 0.3

    private static var lastUserActionAt: TimeInterval?
    /// The last granted foreground cue (toast or popup).
    private static var lastForegroundCueAt: TimeInterval?

    /// Call when a haptic tied to the user's own gesture is about to play.
    static func noteUserAction(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastUserActionAt = now
    }

    /// Whether a passive status cue may play now.
    static func statusAllowed(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let lastUserActionAt else { return true }
        return now - lastUserActionAt >= userActionWindow
    }

    /// The bottom toast slot's light impact (notice redesign v1). Returns
    /// whether this toast may play it: none within `userActionWindow` of the
    /// last foreground cue, so a toast posted twice in one gesture (a tap and
    /// its accessibility action, or two mounted slots) never stacks two
    /// impacts. A granted impact also counts as a user action, keeping
    /// passive cues out of the same slot.
    static func claimToastHaptic(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        claimForegroundCue(now: now, window: userActionWindow)
    }

    /// A popup's cue (alert, dialog, composer notice, pending-send stack).
    /// Every popup vibrates (user rule, 2026-12-05); call when one is about to
    /// appear and play its cue only on true. None within `popupWindow` of the
    /// last foreground cue. A granted cue claims the engine like a user
    /// action, so passive status cues stay out of its slot.
    static func claimPopupHaptic(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        claimForegroundCue(now: now, window: popupWindow)
    }

    private static func claimForegroundCue(now: TimeInterval, window: TimeInterval) -> Bool {
        if let lastForegroundCueAt, now - lastForegroundCueAt < window {
            return false
        }
        lastForegroundCueAt = now
        noteUserAction(now: now)
        return true
    }

    /// Test hook: clears every window so suites do not leak into each other.
    static func reset() {
        lastUserActionAt = nil
        lastForegroundCueAt = nil
    }
}
