import Testing
@testable import ClientCore

@Suite(.serialized) @MainActor struct PopupHapticGateTests {
    /// A popup plays once and owns the engine: a second popup inside the
    /// window stays silent, and passive cues wait out the user-action window.
    @Test func popupClaimsOnceAndHoldsPassiveCues() {
        PopupHapticGate.reset()
        HapticGate.reset()
        #expect(PopupHapticGate.claim(now: 2_000))
        #expect(!HapticGate.statusAllowed(now: 2_000.1))
        #expect(!PopupHapticGate.claim(now: 2_000.29))
        #expect(PopupHapticGate.claim(now: 2_000.4))

        PopupHapticGate.reset()
        #expect(PopupHapticGate.claim(now: 2_000.41))
        PopupHapticGate.reset()
        HapticGate.reset()
    }
}
