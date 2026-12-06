import Foundation

/// A most-recently-used map keyed by session id, bounded to `capacity`
/// entries: inserting past the bound evicts the least recently used key.
/// Reading a key with `value(for:)` counts as a use.
nonisolated struct TimelineSessionLRU<Value> {
    let capacity: Int
    private var values: [String: Value] = [:]
    /// Least recently used first.
    private var order: [String] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { values.count }

    /// The held keys, least recently used first.
    var keys: [String] { order }

    /// The value for `key`, marked as the most recently used.
    mutating func value(for key: String) -> Value? {
        guard let value = values[key] else { return nil }
        touch(key)
        return value
    }

    /// Stores `value` as the most recently used and returns what the bound
    /// evicted (oldest first).
    @discardableResult
    mutating func insert(_ value: Value, for key: String) -> [Value] {
        values[key] = value
        touch(key)
        var evicted: [Value] = []
        while order.count > capacity {
            let oldest = order.removeFirst()
            if let removed = values.removeValue(forKey: oldest) { evicted.append(removed) }
        }
        return evicted
    }

    @discardableResult
    mutating func removeValue(for key: String) -> Value? {
        order.removeAll { $0 == key }
        return values.removeValue(forKey: key)
    }

    mutating func removeAll() {
        values.removeAll()
        order.removeAll()
    }

    private mutating func touch(_ key: String) {
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
    }
}

/// One session's `TimelineChatGroupingCache`, held by reference so the
/// adapter that owns it mutates it in place. Keeping a struct copy in the
/// store instead would share the cache's 3,000-entry buffers between the
/// store and the adapter, and the adapter's next refresh would copy all of
/// them on its first write.
///
/// Exactly one adapter owns a lease at a time. The store hands a session's
/// lease to the newest adapter for that session; an older adapter that is
/// still alive (the same session open in two panes, or a page whose teardown
/// has not run yet) sees `isOwned(by:)` turn false and must continue on a
/// private cache. Two adapters feeding one cache would break the cache's
/// `frozenPrefix` contract (the hint describes the caller's previous input,
/// not another caller's) and the adapter's `reusableUnitCount` reuse of its
/// own previous builds.
@MainActor
final class TimelineChatGroupingCacheLease {
    var cache: TimelineChatGroupingCache
    private weak var owner: AnyObject?

    init(owner: AnyObject, cache: TimelineChatGroupingCache = TimelineChatGroupingCache()) {
        self.owner = owner
        self.cache = cache
    }

    func isOwned(by candidate: AnyObject) -> Bool {
        owner === candidate
    }

    fileprivate func transfer(to newOwner: AnyObject) {
        owner = newOwner
    }
}

/// Keeps the chat grouping cache of the last few sessions across adapters.
///
/// Opening a session from the memory cache builds a new `SessionChatModel`
/// and a new adapter, so the adapter's grouping cache started empty and the
/// first 3,000-row refresh re-grouped every row (b2036 device log: five
/// cached opens of a 3,000-row session; `r.groupMs` 15.9 for the full
/// 3,785-row regroup at line 852). A reopened session now starts from the
/// cache the previous adapter left behind.
///
/// Reuse is proven, not trusted. The new adapter's row models are new
/// objects, so package 1's (row object, snapshot version) frozen prefix
/// cannot span two adapters; the new adapter's prefix tracker starts empty
/// and its first call passes `frozenPrefix: 0`. The cache then runs its own
/// full fingerprint comparison against the previous adapter's last input and
/// reuses units only for the longest value-identical row prefix — the same
/// code path, and the same equivalence contract
/// (`TimelineChatGroupingCacheTests`, `TimelineFrozenPrefixTests`), as any
/// refresh after an edit. The session id only picks the candidate; edits,
/// deletions, history pages, a replaced snapshot or changed notices / cwd /
/// profile all fall back to a partial or full regroup.
///
/// Bounded: `capacity` sessions are kept (plus whatever live adapters still
/// hold). The adapter's memory-warning observer calls `removeAll()`.
/// Switch: UserDefaults `TimelineChatGroupingCacheStore.enabled` (default
/// true); off gives every adapter a private cache, the previous behaviour.
@MainActor
final class TimelineChatGroupingCacheStore {
    static let shared = TimelineChatGroupingCacheStore(capacity: 4)

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "TimelineChatGroupingCacheStore.enabled") as? Bool ?? true
    }

    private var leases: TimelineSessionLRU<TimelineChatGroupingCacheLease>

    init(capacity: Int) {
        leases = TimelineSessionLRU(capacity: capacity)
    }

    var count: Int { leases.count }

    /// Held session ids, least recently used first.
    var sessionIDs: [String] { leases.keys }

    /// Hands `owner` the session's lease, creating an empty one the first
    /// time. A previous owner loses the lease (see
    /// `TimelineChatGroupingCacheLease`).
    func checkout(sessionID: String, owner: AnyObject) -> TimelineChatGroupingCacheLease {
        if let lease = leases.value(for: sessionID) {
            lease.transfer(to: owner)
            return lease
        }
        let lease = TimelineChatGroupingCacheLease(owner: owner)
        leases.insert(lease, for: sessionID)
        return lease
    }

    /// Drops every stored lease. Adapters that hold one keep using it.
    func removeAll() {
        leases.removeAll()
    }
}
