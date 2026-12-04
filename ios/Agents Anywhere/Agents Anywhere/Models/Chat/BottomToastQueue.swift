import Foundation

/// The bottom toast slot's content (notice redesign v1, batch 1).
///
/// The slot shares the end-of-turn Diff pill's place above the composer: at
/// most one toast at a time, ~2 s, no stacking. The cases name what the
/// toast says; the copy and the icon live with the view
/// (`BottomToastKind.title` / `iconName`), so this file stays free of UI.
nonisolated enum BottomToastKind: String, Equatable, Sendable {
    /// A message's copy action (turn action bar / TextKit actions row).
    case messageCopied
    /// The session menu's "复制会话 ID".
    case sessionIDCopied
}

/// Kill switch for the bottom toast and the light impact it plays.
/// `defaults write <bundle> BottomToast.enabled -bool NO` restores the old
/// behaviour: no toast, every copy button plays its own `.selection` again.
nonisolated enum BottomToastSettings {
    static let defaultsKey = "BottomToast.enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }
}

/// Pure single-slot state for the bottom toast. The view-side center owns the
/// clock and the haptic; this only decides what is on screen.
///
/// - Posting the toast that is already up keeps the same entry (no flicker,
///   no second toast) and restarts its 2 s.
/// - Posting a different kind replaces the current one at once.
/// - An entry is gone once `now` reaches its `expiresAt`.
nonisolated struct BottomToastQueue: Sendable {
    /// Official copy toast stays ~2 s (handoff 2026-12-05 §⑥).
    static let displayDuration: TimeInterval = 2

    nonisolated struct Entry: Equatable, Sendable {
        let kind: BottomToastKind
        /// Changes only when a new toast replaces the slot, so the view
        /// animates a replacement but not a refresh of the same toast.
        let serial: Int
        let expiresAt: TimeInterval
    }

    nonisolated struct PostResult: Equatable, Sendable {
        let entry: Entry
        /// False when the same toast was already up and only its timer moved.
        let isNew: Bool
    }

    private(set) var current: Entry?
    private var lastSerial = 0

    init() {}

    mutating func post(_ kind: BottomToastKind, now: TimeInterval) -> PostResult {
        expire(now: now)
        if let current, current.kind == kind {
            let refreshed = Entry(kind: kind, serial: current.serial,
                                  expiresAt: now + Self.displayDuration)
            self.current = refreshed
            return PostResult(entry: refreshed, isNew: false)
        }
        lastSerial += 1
        let entry = Entry(kind: kind, serial: lastSerial,
                          expiresAt: now + Self.displayDuration)
        current = entry
        return PostResult(entry: entry, isNew: true)
    }

    /// Clears the slot once the current entry's time is up. Returns whether
    /// the slot changed.
    @discardableResult
    mutating func expire(now: TimeInterval) -> Bool {
        guard let current, now >= current.expiresAt else { return false }
        self.current = nil
        return true
    }

    /// Clears the slot when `entry` is still exactly the toast on screen
    /// (same serial and deadline), whatever the clock says. The view-side
    /// expiry uses it after sleeping a full window, since its sleep clock and
    /// the uptime clock drift apart across a device sleep. A refresh of the
    /// same toast moves `expiresAt` and a replacement changes `serial`, so a
    /// stale timer never clears a newer toast. Returns whether it cleared.
    @discardableResult
    mutating func clear(ifCurrent entry: Entry) -> Bool {
        guard current == entry else { return false }
        current = nil
        return true
    }

    mutating func dismiss() {
        current = nil
    }
}
