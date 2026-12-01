import Foundation

/// A render-only translation does not relocate content hit targets. The phone
/// drawer therefore hands interaction to one settled surface at a time.
nonisolated struct DrawerInteractionState {
    let isOpen: Bool
    let progress: CGFloat
    let isAnimating: Bool
    let isDragging: Bool
    /// The settle's target is closed (set when the spring starts; `isOpen`
    /// is only published one main-queue turn after it lands).
    var committedClosed = false
    /// The card moves in Core Animation: its model frame is already at the
    /// settle's target, so UIKit hit-tests the closed layout mid-spring.
    var cardInCoreAnimation = false

    var acceptsContentTouches: Bool {
        if !isOpen && !isAnimating && !isDragging && progress <= 0.001 { return true }
        // A fast open→close followed by a tab tap (2026-12-02 device report):
        // the closing spring (~0.4 s) plus the deferred `isOpen` write
        // rejected the tap, so the bar needed a second one. A Core Animation
        // card already sits at its closed model position, so a touch there
        // lands where the reader sees the card arriving.
        return cardInCoreAnimation && committedClosed && !isDragging
    }
    var acceptsSidebarTouches: Bool {
        isOpen && !isAnimating && !isDragging && progress >= 0.999
    }
}
