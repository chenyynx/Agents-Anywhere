import CoreGraphics
import Foundation
import Observation
import Synchronization
import Testing
@testable import ClientCore

/// `DrawerMotionState` replaced the drawer's two environment Bools (batch 1,
/// 2026-12-02). These pin the derivation the phone drawer feeds it and the
/// notification contract the timeline relies on.
@MainActor @Suite struct DrawerMotionStateTests {
    private func inputs(open: Bool, resting: CGFloat, animating: Bool = false,
                        dragging: Bool = false) -> DrawerMotionInputs {
        DrawerMotionInputs(isOpen: open, restingProgress: resting,
                           isAnimating: animating, isDragging: dragging)
    }

    /// How many times a tracked read of `read` is invalidated while `body`
    /// runs. `onChange` fires at most once per arming, which is exactly the
    /// question: did anything invalidate a reader at all.
    private func notifications(of read: @escaping @MainActor () -> Void,
                               during body: () -> Void) -> Int {
        let fired = Mutex(0)
        withObservationTracking { read() } onChange: { fired.withLock { $0 += 1 } }
        body()
        return fired.withLock { $0 }
    }

    @Test func startsSettledAndUncovered() {
        let state = DrawerMotionState()
        #expect(!state.isTransitioning)
        #expect(!state.obscuresDetail)
        #expect(state.untrackedBits == 0)
    }

    @Test func openTransitionsThenSettlesCovered() {
        let state = DrawerMotionState()
        state.apply(inputs(open: false, resting: 0))
        #expect(!state.isTransitioning && !state.obscuresDetail)
        // Pan begins from closed.
        state.apply(inputs(open: false, resting: 0, dragging: true))
        #expect(state.isTransitioning)
        #expect(!state.obscuresDetail)
        // Card leaves the closed edge.
        state.apply(inputs(open: false, resting: 0.5, dragging: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // Released; spring toward open.
        state.apply(inputs(open: false, resting: 0.5, animating: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // Spring landed, `isOpen` not yet published: still transitioning.
        state.apply(inputs(open: false, resting: 1))
        #expect(state.isTransitioning && state.obscuresDetail)
        // `isOpen` published: settled open.
        state.apply(inputs(open: true, resting: 1))
        #expect(!state.isTransitioning)
        #expect(state.obscuresDetail)
        #expect(state.untrackedBits == 2)
    }

    @Test func closeTransitionsThenSettlesUncovered() {
        let state = DrawerMotionState()
        state.apply(inputs(open: true, resting: 1))
        #expect(!state.isTransitioning && state.obscuresDetail)
        state.apply(inputs(open: true, resting: 0.5, animating: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // Card at rest closed but `isOpen` still true for one turn.
        state.apply(inputs(open: true, resting: 0))
        #expect(state.isTransitioning)
        #expect(state.obscuresDetail)
        state.apply(inputs(open: false, resting: 0))
        #expect(!state.isTransitioning)
        #expect(!state.obscuresDetail)
        #expect(state.untrackedBits == 0)
    }

    @Test func interruptedFastCloseThenOpenEndsSettledOpen() {
        let state = DrawerMotionState()
        state.apply(inputs(open: true, resting: 1))
        // Close spring starts.
        state.apply(inputs(open: true, resting: 0.5, animating: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // A pan catches the card mid-settle (the settle is interrupted).
        state.apply(inputs(open: true, resting: 0.5, dragging: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // Released toward open; spring back.
        state.apply(inputs(open: true, resting: 0.5, animating: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        // Never reached closed: obscures never dropped; ends settled open.
        state.apply(inputs(open: true, resting: 1))
        #expect(!state.isTransitioning)
        #expect(state.obscuresDetail)
    }

    @Test func interruptedCloseThatReachedClosedBeforeReopening() {
        let state = DrawerMotionState()
        state.apply(inputs(open: true, resting: 1))
        state.apply(inputs(open: true, resting: 0.5, animating: true))
        state.apply(inputs(open: true, resting: 0, animating: true))
        // Closed edge touched; `isOpen` flips false.
        state.apply(inputs(open: false, resting: 0, animating: true))
        #expect(state.isTransitioning)
        #expect(!state.obscuresDetail)
        // Reopen immediately, before the spring finished.
        state.apply(inputs(open: false, resting: 0.5, dragging: true))
        #expect(state.isTransitioning && state.obscuresDetail)
        state.apply(inputs(open: true, resting: 1))
        #expect(!state.isTransitioning && state.obscuresDetail)
    }

    @Test func unchangedValueDoesNotNotify() {
        let state = DrawerMotionState()
        state.apply(inputs(open: false, resting: 0, dragging: true))
        let count = notifications(of: { _ = state.isTransitioning }) {
            // Still transitioning: a different input, same derived value.
            state.apply(inputs(open: false, resting: 0.5, dragging: true))
            state.apply(inputs(open: false, resting: 0.5, animating: true))
        }
        #expect(count == 0)
    }

    @Test func realFlipNotifiesTrackedReaderOnce() {
        let state = DrawerMotionState()
        let count = notifications(of: { _ = state.isTransitioning }) {
            state.apply(inputs(open: false, resting: 0, dragging: true))
        }
        #expect(count == 1)
        #expect(state.isTransitioning)
    }

    /// The timeline body reads only the untracked copies; a flip must never
    /// invalidate it (the reason this type exists).
    @Test func untrackedCopiesNeverNotify() {
        let state = DrawerMotionState()
        let count = notifications(of: {
            _ = state.currentIsTransitioning
            _ = state.currentObscuresDetail
            _ = state.untrackedBits
        }) {
            state.apply(inputs(open: false, resting: 0.5, dragging: true))
            state.apply(inputs(open: true, resting: 1))
        }
        #expect(count == 0)
        #expect(!state.currentIsTransitioning)
        #expect(state.currentObscuresDetail)
    }

    @Test func partialUpdateLeavesTheOtherValue() {
        let state = DrawerMotionState()
        state.update(obscuresDetail: true)
        state.update(isTransitioning: true)
        #expect(state.isTransitioning && state.obscuresDetail)
        state.update(isTransitioning: false)
        #expect(!state.isTransitioning && state.obscuresDetail)
    }
}
