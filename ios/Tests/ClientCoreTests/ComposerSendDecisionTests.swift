import Testing
@testable import ClientCore

/// A send tapped while the session page is still opening is held and replayed
/// once it is ready; busy states still refuse (b1982 cold-launch flash,
/// pp 2026-12-04).
struct ComposerSendDecisionTests {
    @Test func openingHoldsInsteadOfRefusing() {
        #expect(ComposerSendDecision.resolve(isSending: false, isBusy: false, importCount: 0,
            affordanceAllows: true, isOpening: true) == .hold)
    }

    @Test func readySendsNow() {
        #expect(ComposerSendDecision.resolve(isSending: false, isBusy: false, importCount: 0,
            affordanceAllows: true, isOpening: false) == .send)
    }

    @Test func busyStatesStillRefuseEvenWhileOpening() {
        #expect(ComposerSendDecision.resolve(isSending: true, isBusy: false, importCount: 0,
            affordanceAllows: true, isOpening: true) == .blocked("sending"))
        #expect(ComposerSendDecision.resolve(isSending: false, isBusy: true, importCount: 0,
            affordanceAllows: true, isOpening: true) == .blocked("busy"))
        #expect(ComposerSendDecision.resolve(isSending: false, isBusy: false, importCount: 2,
            affordanceAllows: true, isOpening: true) == .blocked("importing"))
    }

    @Test func aDeadKeyIsNeverHeld() {
        // Stop shape / disabled affordance: nothing to hold.
        #expect(ComposerSendDecision.resolve(isSending: false, isBusy: false, importCount: 0,
            affordanceAllows: false, isOpening: true) == .blocked("affordance"))
    }

    @Test func releaseOnlyWhenHeldAndReady() {
        #expect(ComposerSendDecision.releasesHeldSend(isHeld: true, isOpening: false))
        #expect(!ComposerSendDecision.releasesHeldSend(isHeld: true, isOpening: true))
        #expect(!ComposerSendDecision.releasesHeldSend(isHeld: false, isOpening: false))
    }
}
