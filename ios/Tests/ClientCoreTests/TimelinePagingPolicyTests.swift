import Foundation
import Testing
@testable import ClientCore

/// The paging/return guards as pure state (controller-independent). Every
/// case here pins a behaviour the collection controller previously scattered
/// across closures; deleting any guard turns one of these red.
@Suite struct TimelinePagingPolicyTests {
    @Test func theOpeningHoldsTheTopTriggerUntilRealContentLandsAtTheBottom() {
        var policy = TimelinePagingPolicy()
        policy.beginOpening()
        // An empty or sub-viewport window sits at its own bottom; that must
        // not release the gate (device report 03:55: the empty bottom cleared
        // the gate and the restored window paged history from the top).
        policy.noteLanding(contentIsTallerThanViewport: false, atBottom: true)
        #expect(!policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        // Real content at the bottom releases it.
        policy.noteLanding(contentIsTallerThanViewport: true, atBottom: true)
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
    }

    @Test func aFiredShotNeedsANewGesture() {
        var policy = TimelinePagingPolicy()
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        policy.didAutoLoadOlder()
        #expect(!policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        // A page landing on the top edge does not re-arm it; a gesture does.
        policy.readerMoved()
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
    }

    @Test func aBottomReturnArmedBeforeAReaderMoveIsVoided() {
        var policy = TimelinePagingPolicy()
        policy.armBottomReturn()
        var resolve = policy.resolveBottomReturn()
        #expect(resolve)
        policy.armBottomReturn()
        policy.readerMoved()
        resolve = policy.resolveBottomReturn()
        #expect(!resolve)
    }

    @Test func anUnarmedReturnCannotLand() {
        var policy = TimelinePagingPolicy()
        let resolve = policy.resolveBottomReturn()
        #expect(!resolve)
    }

    @Test func aReaderMoveClearsTheOpeningGate() {
        var policy = TimelinePagingPolicy()
        policy.beginOpening()
        policy.readerMoved()
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
    }

    @Test func theFallbackReleasesTheGate() {
        var policy = TimelinePagingPolicy()
        policy.beginOpening()
        policy.openingFallbackExpired()
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
    }

    // b1927 04:07–04:08: the scroll-to-top fly crossed the 320 pt band and
    // the shot fired mid-air, stopping the fly short of the top.
    @Test func aTopFlyHoldsTheShotUntilItArrives() {
        var policy = TimelinePagingPolicy()
        policy.readerMoved()
        policy.beginTopFly()
        #expect(!policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        let r1 = policy.endTopFly()
        #expect(r1)
        #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        let r2 = policy.endTopFly()
        #expect(!r2)
    }

    // b1927: three step-only pages added 0 pt; the reader sat at the top
    // with the latch spent and nothing new on screen.
    @Test func thinPagesAtTheTopChainUpToTheLimit() {
        var policy = TimelinePagingPolicy()
        for _ in 0..<TimelinePagingPolicy.thinPageChainLimit {
            policy.didAutoLoadOlder()
            let r3 = policy.noteHistoryPageSettled(addedHeight: 0, visibleHeight: 700,
                                                  readerStillNearTop: true)
            #expect(r3)
            #expect(policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        }
        policy.didAutoLoadOlder()
        let r4 = policy.noteHistoryPageSettled(addedHeight: 0, visibleHeight: 700,
                                               readerStillNearTop: true)
        #expect(!r4)
        #expect(!policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
        // A gesture starts a fresh chain.
        policy.readerMoved()
        policy.didAutoLoadOlder()
        let r5 = policy.noteHistoryPageSettled(addedHeight: 0, visibleHeight: 700,
                                              readerStillNearTop: true)
        #expect(r5)
    }

    @Test func aFullPageOrAReaderAwayFromTheTopDoesNotChain() {
        var policy = TimelinePagingPolicy()
        policy.didAutoLoadOlder()
        let r6 = policy.noteHistoryPageSettled(addedHeight: 900, visibleHeight: 700,
                                               readerStillNearTop: true)
        #expect(!r6)
        let r7 = policy.noteHistoryPageSettled(addedHeight: 0, visibleHeight: 700,
                                               readerStillNearTop: false)
        #expect(!r7)
        #expect(!policy.mayAutoLoadOlder(contentIsTallerThanViewport: true))
    }
}
