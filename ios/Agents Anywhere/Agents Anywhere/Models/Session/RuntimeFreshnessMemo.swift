import Foundation

/// When each session's runtime facts were last known fresh, persisted across
/// launches.
///
/// `V2SessionRuntimeModel.lostFreshnessAt` lives only in memory, so it covers
/// a return from the background but not a killed app: a cold launch starts
/// with `isFresh == false` and `lostFreshnessAt == nil`, `wasFreshRecently` is
/// false, and the working row disappears even though the reader watched the
/// turn run seconds before the kill (b2052 device 2026-12-06: `timeline.state
/// to=running fresh=0` at 10:32:45.236 but the first `timeline.working.row
/// has=1` only at 10:32:47.526, after the live read). Remembering the time on
/// disk lets a cold launch inside the same window keep the state the reader
/// left — the read confirms or ends it moments later, exactly as a reconnect
/// does.
@MainActor
enum RuntimeFreshnessMemo {
    private static let key = "aa.runtime.lastFresh"
    /// The same bound `V2SessionRuntimeModel.wasFreshRecently` applies.
    static let window: TimeInterval = 30 * 60
    /// A fresh session applies many times a minute; the marker only needs to
    /// survive the kill, so one write a minute is enough.
    private static let writeInterval: TimeInterval = 60
    private static let maxEntries = 64

    private static var lastWrite: [String: Date] = [:]

    static func markFresh(_ sessionID: V2SessionID, at now: Date = Date()) {
        if let last = lastWrite[sessionID], now.timeIntervalSince(last) < writeInterval {
            return
        }
        lastWrite[sessionID] = now
        var stored = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        stored[sessionID] = now.timeIntervalSince1970
        if stored.count > maxEntries {
            let cutoff = now.timeIntervalSince1970 - window
            stored = stored.filter { $0.value >= cutoff }
        }
        UserDefaults.standard.set(stored, forKey: key)
    }

    /// Sign-out must not leave another account's session markers behind.
    static func clear() {
        lastWrite.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// The last fresh time for this session, or nil once it is older than the
    /// window — the same 30 minutes that bound a reconnect's last known state.
    static func lastFresh(_ sessionID: V2SessionID, now: Date = Date()) -> Date? {
        guard let stored = UserDefaults.standard.dictionary(forKey: key) as? [String: Double],
              let stamp = stored[sessionID] else { return nil }
        let date = Date(timeIntervalSince1970: stamp)
        guard now.timeIntervalSince(date) < window else { return nil }
        return date
    }
}
