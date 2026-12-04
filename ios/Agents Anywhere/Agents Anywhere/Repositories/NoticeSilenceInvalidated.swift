import Foundation

/// Notice redesign batch 2 (§8 静默): a read that was displaced by a newer
/// read or connection lifecycle (`CacheError.invalidated` / `.superseded` in
/// `V2SessionRepository`) is housekeeping, not a failure. It used to land on
/// `entry.error` from the write follow-up round and the socket catch and
/// surface as a 「操作未完成」 toast; with this switch on it is only logged
/// (`notice.silenced` in the diagnostics trail).
///
/// Defaults to on. Rollback without a rebuild:
/// `defaults write <bundle-id> NoticeSilenceInvalidated.enabled -bool NO`.
nonisolated enum NoticeSilenceInvalidated {
    static let defaultsKey = "NoticeSilenceInvalidated.enabled"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// The pure gate: a supersession failure is silenced only while the
    /// switch is on; every other failure always reaches the error channel.
    static func silences(isCacheSupersession: Bool, enabled: Bool = NoticeSilenceInvalidated.enabled) -> Bool {
        enabled && isCacheSupersession
    }
}
