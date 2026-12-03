import Foundation

/// The cache-limit choices shown in Settings. `automatic` (the default)
/// resolves against the device's free space (`LocalCachePolicy.effectiveLimit`).
nonisolated enum LocalCacheLimit: Int, CaseIterable, Identifiable, Sendable {
    case automatic = 0
    case mb512 = 536_870_912
    case gb1 = 1_073_741_824
    case gb2 = 2_147_483_648
    case gb5 = 5_368_709_120

    static let defaultValue = LocalCacheLimit.automatic

    var id: Int { rawValue }

    /// The fixed byte limit, or nil for `automatic`.
    var bytes: Int64? {
        self == .automatic ? nil : Int64(rawValue)
    }

    var title: String {
        self == .automatic
            ? String(localized: "Automatic")
            : LocalCachePolicy.formatted(Int64(rawValue))
    }

    /// Maps a stored raw value, including the retired choices, to the
    /// current option. 256 MB (`268_435_456`) moves up to 512 MB, the old
    /// "Unlimited" (`-1`) becomes Automatic, and anything unknown is the
    /// default.
    static func resolve(storedRawValue raw: Int?) -> LocalCacheLimit {
        guard let raw else { return .defaultValue }
        if let limit = LocalCacheLimit(rawValue: raw) { return limit }
        switch raw {
        case LocalCachePolicy.retiredMB256: return .mb512
        case LocalCachePolicy.retiredUnlimited: return .automatic
        default: return .defaultValue
        }
    }
}

nonisolated struct LocalCacheUsage: Equatable, Sendable {
    let bytes: Int64
    let sessions: Int
}

nonisolated enum LocalCachePolicy {
    static let key = "LocalTimelineStore.cacheLimitBytes"
    /// Automatic keeps at most this much, and never more than a fifth of the
    /// device's free space.
    static let automaticCeiling: Int64 = 1_073_741_824
    /// Raw values of the choices removed in Dec 2026, kept for migration.
    static let retiredMB256 = 268_435_456
    static let retiredUnlimited = -1

    static var current: LocalCacheLimit {
        LocalCacheLimit.resolve(storedRawValue: UserDefaults.standard.object(forKey: key) as? Int)
    }

    static func set(_ value: LocalCacheLimit) {
        UserDefaults.standard.set(value.rawValue, forKey: key)
    }

    /// One-time rewrite of a retired stored value, so every reader (including
    /// `@AppStorage` rows that decode the raw value themselves) sees a current
    /// option. A stored value is always an explicit choice — the old Settings
    /// page only wrote on a tap — so an explicit 1 GB stays 1 GB; a device
    /// that never chose keeps no stored value and gets Automatic.
    static func migrateStoredValue(_ defaults: UserDefaults = .standard) {
        guard let raw = defaults.object(forKey: key) as? Int,
              LocalCacheLimit(rawValue: raw) == nil else { return }
        defaults.set(LocalCacheLimit.resolve(storedRawValue: raw).rawValue, forKey: key)
    }

    /// The limit the store enforces. A fixed choice is used as-is; Automatic
    /// is min(1 GiB, free space / 5), and 1 GiB when free space is unknown.
    static func effectiveLimit(freeBytes: Int64?) -> Int64 {
        effectiveLimit(for: current, freeBytes: freeBytes)
    }

    static func effectiveLimit(for limit: LocalCacheLimit, freeBytes: Int64?) -> Int64 {
        if let bytes = limit.bytes { return bytes }
        guard let freeBytes else { return automaticCeiling }
        return min(automaticCeiling, max(0, freeBytes / 5))
    }

    /// Free space for important data on the app's volume, or nil when the
    /// system cannot say.
    static func deviceFreeBytes() -> Int64? {
        try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    static func formatted(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        // The limits are binary sizes (512 MiB, 1 GiB, ...); decimal `.file`
        // units rendered them as 536.9 MB / 1.07 GB, so the fixed choices
        // looked arbitrary. Binary keeps 512 MB / 1 GB.
        formatter.countStyle = .binary
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.zeroPadsFractionDigits = false
        return formatter.string(fromByteCount: bytes)
    }
}
