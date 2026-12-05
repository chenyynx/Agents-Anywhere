import Foundation
import Testing
@testable import ClientCore

/// The kill switch behind silencing displaced reads (`CacheError.invalidated`
/// / `.superseded`) in `V2SessionRepository`: on by default, and only a
/// supersession is ever silenced.
@Suite @MainActor struct NoticeSilenceInvalidatedTests {
    @Test func theGateSilencesOnlySupersessionWhileEnabled() {
        #expect(NoticeSilenceInvalidated.silences(isCacheSupersession: true, enabled: true))
        #expect(!NoticeSilenceInvalidated.silences(isCacheSupersession: false, enabled: true))
        #expect(!NoticeSilenceInvalidated.silences(isCacheSupersession: true, enabled: false))
        #expect(!NoticeSilenceInvalidated.silences(isCacheSupersession: false, enabled: false))
    }

    @Test func theSwitchDefaultsOnAndCanBeTurnedOff() {
        let defaults = UserDefaults.standard
        let key = NoticeSilenceInvalidated.defaultsKey
        let saved = defaults.object(forKey: key)
        defer {
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        #expect(NoticeSilenceInvalidated.enabled)
        defaults.set(false, forKey: key)
        #expect(!NoticeSilenceInvalidated.enabled)
        #expect(!NoticeSilenceInvalidated.silences(isCacheSupersession: true))
    }
}
