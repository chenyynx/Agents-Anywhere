import Foundation

/// The local row store (route B) is always on in the app: it is the only
/// on-disk home of cached rows, drafts and queued sends. The JSON archive is
/// just the fallback for a database that cannot open.
///
/// The type is intentionally nonisolated: `V2LocalStore` is an actor and
/// opens the database from its own executor, never from the main actor.
nonisolated enum LocalTimelineStore {
    /// The retired Settings opt-out ("Local transcript cache (Beta)").
    static let defaultsKey = "LocalTimelineStore.enabled"

    /// Default for direct store constructions (tests, probes), which stay
    /// JSON-only unless a gate passes `-aa.localdb`. The app passes `true`.
    static var enabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-aa.localdb")
    }

    /// Drops the retired opt-out, so a device that once turned the Beta
    /// toggle off does not carry a dead preference around. The app ignores
    /// the value either way.
    static func retireOptOut(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }
}
