import Foundation

/// b1923: keeps a drawer tap's frame free of the work a session page used to
/// do inside it (the in-memory transcript's mount, the replaced pane's
/// teardown), and paces a cold open's content with the official fade.
///
/// Device probe b1922: reopening an in-memory session from the drawer held
/// the tap's own frame 183–221 ms (worstAt=0), so the drawer's close and
/// the tap highlight only started after it.
///
/// Kill switch: `UserDefaults` `SessionOpenDeferral.enabled` = NO restores the
/// b1922 behavior (mount on the tap, release at once, no fade).
nonisolated enum SessionOpenDeferral {
    static let defaultsKey = "SessionOpenDeferral.enabled"
    /// Official cold-open fade, measured from a 60 fps screen recording
    /// (2026-12-02): opacity only, ease-out (cubic fits best), ≈ 0.22 s.
    static let fadeDuration: TimeInterval = 0.22
    /// Past the drawer's close spring before replaced panes are released.
    static let releaseDelay: TimeInterval = 0.6
    /// A tap mark older than this belongs to no page that is mounting now.
    static let markLifetime: TimeInterval = 1

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// Same timebase as `CACurrentMediaTime()`; replaceable in tests.
    nonisolated(unsafe) static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    nonisolated(unsafe) private static var marks: [V2SessionID: TimeInterval] = [:]

    /// The drawer's session row was tapped. Main thread only.
    static func noteDrawerOpen(_ id: V2SessionID) {
        marks[id] = now()
    }

    /// The tap time for the page mounting `id`, consumed once. A stale mark
    /// (a tap whose page never mounted) is dropped. Main thread only.
    static func consumeDrawerOpen(_ id: V2SessionID) -> TimeInterval? {
        guard let at = marks.removeValue(forKey: id) else { return nil }
        return now() - at <= markLifetime ? at : nil
    }

    static func resetForTesting() { marks.removeAll() }
}
