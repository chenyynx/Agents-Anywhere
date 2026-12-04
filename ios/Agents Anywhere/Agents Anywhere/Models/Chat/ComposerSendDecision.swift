import Foundation

/// What a send tap (or a dictation send) does at the dock, resolved as a pure
/// function so the "hold while the page opens" rule is unit-testable.
///
/// Opening (`!isOpeningReady`) used to be folded into the composer's busy
/// flag: the empty-draft voice key turned into the dimmed terracotta send
/// glyph for ~40 ms at every cold launch (b1982 log, pp 2026-12-04), and a tap
/// while opening was dropped. Now opening only *holds* the send: the key keeps
/// its normal look, the draft stays in the editor untouched, and the dock
/// replays the same send once the page reports ready. The replay goes back
/// through this decision, so whatever turn state the page settled into
/// (running → queue/steer, idle → send) routes it, exactly like a fresh tap.
enum ComposerSendDecision: Equatable {
    /// Refused outright; the reason is the `composer.send.blocked` detail.
    case blocked(String)
    /// Held until the page is ready; nothing is committed yet.
    case hold
    /// Commit now.
    case send

    static func resolve(isSending: Bool, isBusy: Bool, importCount: Int,
                        affordanceAllows: Bool, isOpening: Bool) -> ComposerSendDecision {
        if isSending { return .blocked("sending") }
        if isBusy { return .blocked("busy") }
        if importCount > 0 { return .blocked("importing") }
        if !affordanceAllows { return .blocked("affordance") }
        return isOpening ? .hold : .send
    }

    /// The held send is replayed when the page stops opening.
    static func releasesHeldSend(isHeld: Bool, isOpening: Bool) -> Bool {
        isHeld && !isOpening
    }
}
