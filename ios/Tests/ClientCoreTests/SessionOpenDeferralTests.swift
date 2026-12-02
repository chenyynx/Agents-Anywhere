import Foundation
import Testing
@testable import ClientCore

@Suite(.serialized) @MainActor struct SessionOpenDeferralTests {
    init() {
        SessionOpenDeferral.resetForTesting()
        SessionOpenDeferral.now = { ProcessInfo.processInfo.systemUptime }
        UserDefaults.standard.removeObject(forKey: SessionOpenDeferral.defaultsKey)
    }

    @Test func tapMarkIsConsumedOnce() {
        var clock: TimeInterval = 100
        SessionOpenDeferral.now = { clock }
        SessionOpenDeferral.noteDrawerOpen("s1")
        clock = 100.05
        #expect(SessionOpenDeferral.consumeDrawerOpen("s1") == 100)
        #expect(SessionOpenDeferral.consumeDrawerOpen("s1") == nil)
        #expect(SessionOpenDeferral.consumeDrawerOpen("s2") == nil)
    }

    @Test func staleTapMarkIsDropped() {
        var clock: TimeInterval = 10
        SessionOpenDeferral.now = { clock }
        SessionOpenDeferral.noteDrawerOpen("s1")
        clock = 10 + SessionOpenDeferral.markLifetime + 0.01
        #expect(SessionOpenDeferral.consumeDrawerOpen("s1") == nil)
        // A dropped mark stays dropped.
        clock = 10
        #expect(SessionOpenDeferral.consumeDrawerOpen("s1") == nil)
    }

    @Test func killSwitchDefaultsOnAndHonorsNo() {
        #expect(SessionOpenDeferral.isEnabled)
        UserDefaults.standard.set(false, forKey: SessionOpenDeferral.defaultsKey)
        #expect(!SessionOpenDeferral.isEnabled)
        UserDefaults.standard.removeObject(forKey: SessionOpenDeferral.defaultsKey)
        #expect(SessionOpenDeferral.isEnabled)
    }

    @Test func officialFadeParameters() {
        #expect(SessionOpenDeferral.fadeDuration == 0.22)
        #expect(SessionOpenDeferral.releaseDelay > SessionOpenDeferral.fadeDuration)
    }
}
