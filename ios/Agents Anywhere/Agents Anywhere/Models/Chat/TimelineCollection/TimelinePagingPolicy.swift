import Foundation

/// The timeline's paging/return guards as one pure state machine.
///
/// The rules that decide *whether* a load or a return may run live here so
/// they are testable without UIKit: the collection controller feeds it facts
/// (viewport, reader actions, page completions) and asks it before firing.
/// The controller still owns the gesture/geometry; this type only owns the
/// guards that previously scattered across five closures.
nonisolated struct TimelinePagingPolicy: Equatable, Sendable {
    /// The near-top auto-load latch: one shot per reader gesture.
    private(set) var olderArmed = true
    /// Opening holds the top-edge trigger until the bottom is observed.
    private(set) var openingBottomPending = false
    /// Counts reader-driven position changes; an armed return from before one
    /// must not land.
    private(set) var readerIntentGeneration = 0
    /// The generation an armed bottom return was taken under, or nil when no
    /// return is armed.
    private(set) var armedReturnGeneration: Int?
    /// A status-bar scroll-to-top fly is in the air. The near-top band is
    /// 320 pt deep, so the fly crosses it ~300 pt before it arrives; firing
    /// there stopped the fly short of the top and the reader tapped again
    /// into the page's settle window (b1927 04:07–04:08: five snaps to -113).
    private(set) var topFlyActive = false
    /// Consecutive pages that landed while the reader stayed in the near-top
    /// band yet grew the content by less than a viewport. A page of tool
    /// steps folds into the existing top step group and adds ~0 pt (b1927:
    /// 51852 → 51852 three times), so the one-shot latch left the reader at
    /// the top with nothing new and no further load.
    private(set) var thinPageChain = 0
    static let thinPageChainLimit = 5

    /// How close to the top edge (content offset + top inset) starts the next
    /// older page. Mature chat lists prefetch ahead of the reader: a page that
    /// only starts at the very top makes the reader wait at a spinner, and the
    /// old 320 pt band was less than half a phone screen. One and a half
    /// screens keeps a full screen of history ahead of the finger while the
    /// page reads (disk first, ~ms); never less than the old band.
    static func olderPrefetchDistance(visibleHeight: CGFloat) -> CGFloat {
        guard visibleHeight.isFinite, visibleHeight > 0 else { return 320 }
        return max(320, (visibleHeight * 1.5).rounded())
    }

    /// The band the controller uses: the prefetch band while the reader is
    /// browsing, the old 320 pt band while they rest at the bottom (a short
    /// session must not page on open and lose the bottom follow).
    static func olderAutoLoadDistance(visibleHeight: CGFloat, readerAtBottom: Bool) -> CGFloat {
        readerAtBottom ? 320 : olderPrefetchDistance(visibleHeight: visibleHeight)
    }

    /// The near-top trigger may fire. Pure: the caller owns the viewport.
    func mayAutoLoadOlder(contentIsTallerThanViewport: Bool) -> Bool {
        guard !openingBottomPending, !topFlyActive, olderArmed else { return false }
        return contentIsTallerThanViewport
    }

    /// Firing consumes the shot until the next gesture re-arms it.
    mutating func didAutoLoadOlder() { olderArmed = false }

    /// The viewport left the near-top band; the latch re-arms on its own.
    /// Distinct from `readerMoved()`: no intent generation bump, so a layout
    /// change cannot void an armed bottom return.
    mutating func noteViewportLeftTop() {
        olderArmed = true
        thinPageChain = 0
    }

    /// The reader asked for the top; hold the near-top shot until the fly
    /// arrives or is cut off.
    mutating func beginTopFly() { topFlyActive = true }

    /// The fly arrived or stopped. Returns whether one was in the air, so the
    /// caller re-checks the near-top band exactly once.
    @discardableResult
    mutating func endTopFly() -> Bool {
        defer { topFlyActive = false }
        return topFlyActive
    }

    /// A history page finished settling. A thin page (less than a viewport of
    /// new height) that left the reader in the near-top band re-arms the shot
    /// so the next page loads without a gesture, up to `thinPageChainLimit`
    /// in a row. Returns whether it re-armed.
    @discardableResult
    mutating func noteHistoryPageSettled(addedHeight: CGFloat, visibleHeight: CGFloat,
                                         readerStillNearTop: Bool) -> Bool {
        guard readerStillNearTop, addedHeight < visibleHeight else {
            thinPageChain = 0
            return false
        }
        guard thinPageChain < Self.thinPageChainLimit else { return false }
        thinPageChain += 1
        olderArmed = true
        return true
    }

    /// A new reader gesture: re-arm the near-top shot and count the intent.
    mutating func readerMoved() {
        olderArmed = true
        thinPageChain = 0
        topFlyActive = false
        readerIntentGeneration &+= 1
        openingBottomPending = false
    }

    /// A history page request counts as reader intent but must not re-arm the
    /// near-top shot or release the opening gate.
    mutating func noteHistoryPaging() {
        readerIntentGeneration &+= 1
    }

    /// The opening asked for the bottom; hold the top trigger until it lands.
    mutating func beginOpening() {
        openingBottomPending = true
    }

    /// The opening's bottom landing was observed (only real content counts).
    mutating func noteLanding(contentIsTallerThanViewport: Bool, atBottom: Bool) {
        guard openingBottomPending, contentIsTallerThanViewport, atBottom else { return }
        openingBottomPending = false
    }

    /// The opening's bounded fallback expired; the trigger is free again.
    mutating func openingFallbackExpired() {
        openingBottomPending = false
    }

    /// A request wants a window replacement to land at the bottom.
    mutating func armBottomReturn() {
        armedReturnGeneration = readerIntentGeneration
    }

    /// The window replaced; whether the armed return may still land.
    mutating func resolveBottomReturn() -> Bool {
        guard let generation = armedReturnGeneration else { return false }
        armedReturnGeneration = nil
        return generation == readerIntentGeneration
    }

    /// The window replacement resolved without a landing (reader moved on).
    mutating func disarmBottomReturn() {
        armedReturnGeneration = nil
    }
}
