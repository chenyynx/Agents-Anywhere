import Foundation

/// The bottom toast slot's content (notice redesign v1, batch 1).
///
/// The slot shares the end-of-turn Diff pill's place above the composer: at
/// most one toast at a time, no stacking. The cases name what the toast says;
/// the fixed copy and the icon live with the view (`BottomToastKind.title` /
/// `iconName`), so this file stays free of UI. The text-carrying cases bring
/// copy that is already localized by its producer.
nonisolated enum BottomToastKind: Equatable, Sendable {
    /// A message's copy action (turn action bar / TextKit actions row).
    case messageCopied
    /// A queued message's copy action. The official Chat page shows the short
    /// 「已复制」 here, not 「已复制消息」 (pp 2026-12-05).
    case copied
    /// The session menu's "复制会话 ID".
    case sessionIDCopied
    /// A command or a model switch succeeded (the former top
    /// `CommandSuccessToast`): its title and optional detail line.
    case commandSucceeded(title: String, detail: String?)
    /// An operation result routed by `NoticeRouter` (zone ⑥): a failure or a
    /// success with its title and optional detail.
    case notice(title: String, detail: String?, isFailure: Bool)

    /// Whether the toast carries producer copy rather than a fixed phrase.
    var carriesText: Bool {
        switch self {
        case .messageCopied, .copied, .sessionIDCopied: false
        case .commandSucceeded, .notice: true
        }
    }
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
    /// A toast carrying a sentence (a command result, a routed failure) needs
    /// time to be read; it keeps the 4 s the old command toast had.
    static let textDisplayDuration: TimeInterval = 4

    static func duration(for kind: BottomToastKind) -> TimeInterval {
        kind.carriesText ? textDisplayDuration : displayDuration
    }

    nonisolated struct Entry: Equatable, Sendable {
        let kind: BottomToastKind
        /// Which slot draws it: nil for the chat page's shared slot (the Diff
        /// pill's place), or the id of a scoped slot that a `NoticeRouter`
        /// host mounts over its own screen.
        let host: String?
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

    mutating func post(_ kind: BottomToastKind, host: String? = nil, now: TimeInterval) -> PostResult {
        expire(now: now)
        let expiresAt = now + Self.duration(for: kind)
        if let current, current.kind == kind, current.host == host {
            let refreshed = Entry(kind: kind, host: host, serial: current.serial, expiresAt: expiresAt)
            self.current = refreshed
            return PostResult(entry: refreshed, isNew: false)
        }
        lastSerial += 1
        let entry = Entry(kind: kind, host: host, serial: lastSerial, expiresAt: expiresAt)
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

    /// Clears the slot when its toast belongs to `host` (a slot that left the
    /// screen). Returns whether it cleared.
    @discardableResult
    mutating func dismiss(host: String?) -> Bool {
        guard let current, current.host == host else { return false }
        self.current = nil
        return true
    }
}
