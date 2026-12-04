import Testing
@testable import ClientCore

@Suite(.serialized) @MainActor struct HapticGateTests {
    /// A user-action haptic owns the engine for `userActionWindow`; a passive
    /// status cue inside that window is dropped instead of colliding with it.
    @Test func passiveCuesStaySilentInsideTheUserActionWindow() {
        HapticGate.reset()
        #expect(HapticGate.statusAllowed(now: 1_000))

        HapticGate.noteUserAction(now: 1_000)
        #expect(!HapticGate.statusAllowed(now: 1_000))
        #expect(!HapticGate.statusAllowed(now: 1_000.149))
        // The exact boundary is not representable as a Double subtraction
        // (1000.15 - 1000.0 is 0.1499999...); assert just past it instead.
        #expect(HapticGate.statusAllowed(now: 1_000.2))

        HapticGate.reset()
        #expect(HapticGate.statusAllowed(now: 1_000))
    }

    /// The bottom toast's light impact plays once per window: a second post
    /// inside it (a tap and its accessibility action) stays silent, and a
    /// granted impact keeps passive cues out like any user action.
    @Test func toastHapticIsDeduplicatedInsideTheWindow() {
        HapticGate.reset()
        #expect(HapticGate.claimToastHaptic(now: 2_000))
        #expect(!HapticGate.claimToastHaptic(now: 2_000.1))
        #expect(!HapticGate.statusAllowed(now: 2_000.1))
        #expect(HapticGate.claimToastHaptic(now: 2_000.2))

        HapticGate.reset()
        #expect(HapticGate.claimToastHaptic(now: 2_000.21))
        HapticGate.reset()
    }

    /// A popup plays once and owns the engine: a second popup inside the
    /// window stays silent, and passive cues wait out the user-action window.
    /// (Folded in from the former `PopupHapticGateTests`.)
    @Test func popupClaimsOnceAndHoldsPassiveCues() {
        HapticGate.reset()
        #expect(HapticGate.claimPopupHaptic(now: 2_000))
        #expect(!HapticGate.statusAllowed(now: 2_000.1))
        #expect(!HapticGate.claimPopupHaptic(now: 2_000.29))
        #expect(HapticGate.claimPopupHaptic(now: 2_000.4))

        HapticGate.reset()
        #expect(HapticGate.claimPopupHaptic(now: 2_000.41))
        HapticGate.reset()
    }

    /// Toasts and popups share one last-cue time: a toast right after a popup
    /// stays silent inside the toast window, a popup right after a toast stays
    /// silent inside the (longer) popup window, and `reset()` clears both.
    @Test func toastAndPopupShareOneLastCueTime() {
        HapticGate.reset()
        #expect(HapticGate.claimPopupHaptic(now: 3_000))
        #expect(!HapticGate.claimToastHaptic(now: 3_000.1))
        #expect(HapticGate.claimToastHaptic(now: 3_000.2))
        // 0.2 s after the toast: past the toast window, inside the popup one.
        #expect(!HapticGate.claimPopupHaptic(now: 3_000.4))
        #expect(HapticGate.claimPopupHaptic(now: 3_000.55))

        HapticGate.reset()
        #expect(HapticGate.claimToastHaptic(now: 3_000.56))
        HapticGate.reset()
        #expect(HapticGate.claimPopupHaptic(now: 3_000.57))
        #expect(HapticGate.statusAllowed(now: 3_000.8))
        HapticGate.reset()
    }
}
