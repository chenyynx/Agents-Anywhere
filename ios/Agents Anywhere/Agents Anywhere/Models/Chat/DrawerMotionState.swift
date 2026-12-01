import CoreGraphics
import Foundation
import Observation

/// What the phone drawer's motion is derived from: the committed open flag,
/// the card's resting progress (0 closed … 1 open), a running settle, and a
/// pan in flight.
nonisolated struct DrawerMotionInputs: Equatable, Sendable {
    var isOpen: Bool
    var restingProgress: CGFloat
    var isAnimating: Bool
    var isDragging: Bool

    /// The drawer moves: a pan, a settle, or a resting position that has not
    /// reached the committed side yet (`isOpen` is published one main-queue
    /// turn after the spring lands).
    var isTransitioning: Bool {
        isAnimating || isDragging || restingProgress != (isOpen ? 1 : 0)
    }

    /// The drawer covers the page at all.
    var obscuresDetail: Bool {
        isOpen || restingProgress > 0
    }
}

/// The drawer's motion for the pages it covers: one reference per drawer,
/// injected once (`\.drawerMotion`), whose identity never changes.
///
/// Replaces the `sidebarDrawerObscuresDetail` / `sidebarDrawerIsTransitioning`
/// environment `Bool`s. Every flip of those invalidated every view that
/// declared them — the timeline host and the session page body among them —
/// 2–8 times per drawer open/close (b1902 `timeline.body.cause drawer`). Now
/// only code that reads the tracked properties observes a flip:
///
/// - leaf views that render from it read `isTransitioning` / `obscuresDetail`
///   in their own small body;
/// - big bodies (the timeline host, the session page) must not read the
///   tracked properties in `body` at all. Callbacks read `current…`, which is
///   `@ObservationIgnored`, so no dependency forms even when a closure runs
///   inside an update pass.
@MainActor @Observable
final class DrawerMotionState {
    /// True while the drawer moves (pan, settle, column animation).
    private(set) var isTransitioning = false
    /// True while the drawer covers the page at all (open or resting > 0).
    private(set) var obscuresDetail = false
    /// Untracked copies for callbacks and diagnostics.
    @ObservationIgnored private(set) var currentIsTransitioning = false
    @ObservationIgnored private(set) var currentObscuresDetail = false

    init() {}

    /// Bits for body-cause probes: 1 = transitioning, 2 = obscures. Untracked.
    var untrackedBits: Int {
        (currentIsTransitioning ? 1 : 0) | (currentObscuresDetail ? 2 : 0)
    }

    /// The phone drawer's full derivation.
    func apply(_ inputs: DrawerMotionInputs) {
        update(isTransitioning: inputs.isTransitioning, obscuresDetail: inputs.obscuresDetail)
    }

    /// Writes only on a real change, so an unchanged value notifies nobody.
    func update(isTransitioning: Bool? = nil, obscuresDetail: Bool? = nil) {
        if let isTransitioning {
            currentIsTransitioning = isTransitioning
            if self.isTransitioning != isTransitioning { self.isTransitioning = isTransitioning }
        }
        if let obscuresDetail {
            currentObscuresDetail = obscuresDetail
            if self.obscuresDetail != obscuresDetail { self.obscuresDetail = obscuresDetail }
        }
    }
}
