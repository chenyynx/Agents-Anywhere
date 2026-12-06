import UIKit

/// The transcript's single content-offset writer.
///
/// It owns the official placement state machine, resolves the target from the
/// placement on every event and frame (never from a cached offset), and moves
/// the list either by placing directly or through the Mover. Safe-area (and
/// thus keyboard and composer) changes are written here too, because the
/// official surface has exactly one inset owner.
///
/// The controller supplies geometry through closures and forwards native
/// events; nothing else may write `contentOffset` while the driver is active.
@MainActor
final class TimelineAnchorDriver {
    struct Inputs {
        /// Content height of the prepared layout.
        var contentHeight: () -> CGFloat
        /// Content-space top of a row, nil when it is not in the window.
        var rowStart: (String) -> CGFloat?
        /// The row under the viewport top and how far into it the top sits.
        var readingAnchor: (CGFloat) -> (id: String, offsetIntoRow: CGFloat)?
        /// First row of the window (status-bar scroll-to-top target).
        var firstRowID: () -> String?
        /// The measured viewport reached the bottom (opening mask release).
        var onBottomArrived: (() -> Void)?
        /// Placement transitions, for the client diagnostics trail. Args are
        /// the previous placement, the new placement and the event that
        /// caused it.
        var onPlacementChanged: ((String, String, String) -> Void)?
        /// Mover transitions for the client diagnostics trail: `start`,
        /// `retarget` (only when the spring actually changes) and `arrived`.
        /// The detail carries the spring, target/position/delta and whether
        /// content growth or an explicit request started the motion.
        var onMoverEvent: ((String, [String: String]) -> Void)?
        /// Lays the collection out in the current frame until every visible
        /// cell sits on its layout frame (rows realized by a jump or a fly
        /// frame measure themselves inside that pass). Nil: one
        /// `layoutIfNeeded`.
        var settleLayout: (() -> Void)?
    }

    private(set) weak var scrollView: UICollectionView?
    private let inputs: Inputs

    private(set) var state = TimelineAnchorState()
    private var mover: TimelineAnchorMover
    /// The placement the running Mover was started for. A placement change is
    /// a new motion: the Pace shift must not carry across it (the target jump
    /// between `.end` and `.row` is a real distance to animate, not content
    /// growth to track 1:1).
    private var moverPlacement: TimelineAnchorPlacement?
    /// When the running motion was started. A second height change within one
    /// insert (row insert then group remeasure, ~13 ms apart on device
    /// 2026-11-15) must keep the crisp content spring; only a stream whose
    /// next chunk arrives later than that window earns the 0.4 s catch-up.
    private var moverStartedAt: CFTimeInterval = 0
    /// The next `.move` was requested by content growth, so a fresh motion
    /// uses the short content spring instead of the 0.4 s catch-up ease.
    private var pendingContentMove = false
    /// A user-requested scroll-to-top must show the whole distance. The
    /// official long-jump path pre-places one viewport short, which reads as
    /// an instant jump when the list is tens of thousands of points tall.
    private var fullDistanceMotion = false
    /// The running motion was started by content growth (not by an explicit
    /// scroll request), so continuous growth keeps the plain ease follow.
    private var moverIsContent = false
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var pageInsets: UIEdgeInsets = .zero
    private var isApplying = false
    /// The content height the last scroll event saw. A scroll callback whose
    /// height differs is a UIKit layout correction from the content change,
    /// not a reader scroll: while the reader follows `.end`, it must not flip
    /// the placement to `.reading` (keyboard up + pending row insert, device
    /// 2026-11-14).
    private var lastObservedContentHeight: CGFloat?
    /// The last offset seen outside a running Mover, for the diagnostics
    /// trail. A scroll callback that moves the page by more than a few points
    /// while the driver is not writing and the Mover is not running is an
    /// external write (UIKit layout correction, inset apply) — the shape the
    /// "page jumped instead of scrolling" report describes (device 2026-11-15).
    private var lastObservedOffset: CGFloat?
    /// The last `.end` target this driver followed and when. A target that
    /// shrinks within the window is an estimated-height correction from the
    /// same insert, not a new layout.
    private var lastContentTarget: CGFloat?
    private var lastContentTargetAt: CFTimeInterval = 0
    /// A send pins the page to the bottom until the reader takes over. While
    /// set, a UIKit layout correction following `.end` re-places the follow
    /// instead of flipping to `.reading`: the working-row → tool-row swap is
    /// exactly the correction that must not stop the page short of the new
    /// bottom (device 2026-11-15 02:00:53). Cleared by any reader gesture.
    private var stickyFollow = false
    private var isSuspended = false
    private var isInteractionPresented = false
    private var didReportOpeningArrival = false
    /// While a history page is being inserted, the reading placement is the
    /// single offset source. Content-height events re-resolve it directly
    /// instead of starting the normal growth Mover.
    private var isHistoryPaging = false
    /// The viewport was at the bottom before the inset change now being
    /// applied. Consumed by `applyInsets` so a keyboard/composer transition
    /// keeps the bottom follow even if another update lost the placement.
    private var adoptEndOnNextInsetChange = false
#if DEBUG
    /// Gate counter: how many Mover motions actually started.
    private(set) var debugMoveStarts = 0
    /// Gate probe: a programme-driven scroll must be interpreted differently
    /// while a Mover spring is still travelling.
    var debugMoverRunning: Bool { mover.isRunning }
#endif

    init(scrollView: UICollectionView, inputs: Inputs) {
        self.scrollView = scrollView
        self.inputs = inputs
        self.mover = TimelineAnchorMover(position: scrollView.contentOffset.y)
    }

    // MARK: - Geometry

    private var pixel: CGFloat {
        TimelineSpringFollow.pixel(displayScale: scrollView?.traitCollection.displayScale ?? 2)
    }

    /// The opening's first real landing has been placed and reported. The
    /// controller uses it to stop direct-placing the bottom on later
    /// re-asserts: once the landing is done, the window may still be filling
    /// and a direct write lands a mid-fill bottom in one frame (the jump a
    /// reader sees right after entering a session, pp 2026-11-26).
    var hasReportedOpeningArrival: Bool { didReportOpeningArrival }

    /// A new opening starts: the "landed" fact belongs to the previous
    /// session. The flag must reset per opening, or every session after the
    /// first skips the cold landing and opens mid-list / glides from the top
    /// (b1648 regression: begins flew from −113 to the bottom with the
    /// `content` spring).
    func resetOpeningArrival() { didReportOpeningArrival = false }

    /// The offset the `.end` placement resolves to right now, without writing
    /// anything. Nil while the reader owns the position: the send flight uses
    /// this to predict where a just-appended row will rest before the bottom
    /// follow finishes, and must not predict against a target the driver is
    /// not following (pp 2026-11-29: 从输入框飞出去的时候还是有延迟).
    var endTargetOffset: CGFloat? {
        guard state.placement == .end,
              state.motion != .dragging, state.motion != .coasting else { return nil }
        return state.placement.target(in: geometry())
    }

    private func geometry(titleTop: CGFloat? = nil, bottom: CGFloat? = nil) -> TimelineAnchorGeometry {
        let view = scrollView
        return TimelineAnchorGeometry(
            contentHeight: inputs.contentHeight(),
            containerHeight: view?.bounds.height ?? 0,
            topInset: titleTop ?? (view?.adjustedContentInset.top ?? 0),
            bottomInset: bottom ?? (view?.adjustedContentInset.bottom ?? 0),
            rowStart: inputs.rowStart,
            readingAnchor: inputs.readingAnchor)
    }

    private func bottomTarget(topInset: CGFloat, bottomInset: CGFloat,
                              contentHeight: CGFloat? = nil) -> CGFloat {
        TimelineOffsetTarget.bottomOffset(
            contentHeight: contentHeight ?? inputs.contentHeight(),
            containerHeight: scrollView?.bounds.height ?? 0,
            topInset: topInset,
            bottomInset: bottomInset)
    }

    private func currentAnchor() -> (id: String, offsetIntoRow: CGFloat)? {
        guard let view = scrollView else { return nil }
        return inputs.readingAnchor(view.contentOffset.y)
    }

    private func isAtEnd() -> Bool {
        guard let view = scrollView else { return false }
        return geometry().isAtEnd(offset: view.contentOffset.y,
                                  displayScale: view.traitCollection.displayScale)
    }

    /// `allowSlack` keeps the one-viewport emergency margin for direct
    /// placements of a possibly stale anchor. A Mover step is a live,
    /// in-range value: the slack let a spring overshoot be written past the
    /// content bottom, where UIKit's clamp/rubber-band and the next tick's
    /// reseed produced a second oscillation (device report 2026-10-31 07:10).
    private func writeOffset(_ y: CGFloat, allowSlack: Bool = true) {
        guard let view = scrollView, y.isFinite else { return }
        // Every other writer trusts its target. A stale placement or an
        // out-of-content anchor can resolve to a value tens of thousands of
        // points outside the scrollable range; UIKit then accepts it during
        // a layout update and the viewport goes blank. Keep one viewport of
        // overscroll slack, never more.
        let geometry = geometry()
        let topLimit = -geometry.topInset
        let bottomLimit = max(topLimit,
            geometry.contentHeight - geometry.containerHeight + geometry.bottomInset)
        let slack = allowSlack ? max(geometry.containerHeight, 1) : 0
        let clamped = min(max(y, topLimit - slack), bottomLimit + slack)
        if abs(clamped - y) > 1 {
#if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteHistory(
                "driver clamp target=\(y) clamped=\(clamped) "
                + "contentH=\(geometry.contentHeight) containerH=\(geometry.containerHeight)")
#endif
        }
        guard abs(view.contentOffset.y - clamped) >= 0.5 else { return }
        isApplying = true
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: clamped), animated: false)
        isApplying = false
    }

    // MARK: - Safe area (inset owner)

    /// Applies the official inset and keeps the reader's place across the
    /// write. A change with an ambient animation (keyboard, `inherited=0.383s`
    /// on device) is written directly and rides it. A composer-only change
    /// arrives with **no** animation transaction (`inherited=0.000s`, b558
    /// probe): writing the offset directly there was a measured 49 pt hard
    /// jump, so the follow adds a 0.24 s spring matched to the composer's
    /// `.smooth(duration: 0.24)` (fix `499b3e3f`, device-verified on b559).
    /// A shrink moves the offset before the inset so UIKit cannot clamp it
    /// against the old maximum.
    /// `wasAtBottom` is the viewport's geometric verdict *before* this inset
    /// change. A reader resting on the bottom keeps following the new bottom
    /// even if a layout update flipped the placement to `.reading` during the
    /// transition (keyboard show/hide; device reports 2026-10-31 06:26 and
    /// 06:44).
    func updateSafeAreaInsets(_ insets: UIEdgeInsets, wasAtBottom: Bool = false) {
        pageInsets = insets
        // The caller's flag is an *asynchronously published* viewport sample,
        // so it can lag the inset change arriving now — and it lies exactly
        // when the inset moves (Bug 经验库 Agents-Anywhere「输入条上滑弹不起
        // 键盘」再终章：静息几何 gap=213 而标记仍报"在底"＝标记说谎). Live geometry is
        // the truth the driver's own placement uses, so either source counts:
        // a page resting on the bottom follows the new bottom instead of
        // staying put and leaving the last rows short of the composer by the
        // inset delta, until the next gesture re-answers the placement
        // (pp 2026-11-16: the keyboard/dock transition left 「中间空了一大截，
        // 滑一下就落下来」).
        adoptEndOnNextInsetChange = wasAtBottom || isAtEnd()
        applyInsets()
    }

    /// UIKit's own safe area changed (window attach, nav bar, rotation). The
    /// official formula subtracts it from the page proxy, so the inset must be
    /// recomputed when it moves: a page can attach before UIKit installs that
    /// safe area, and the later addition would otherwise be counted twice
    /// (a new session rested its first row ~100 pt too low, 2026-10-28).
    func containerInsetsChanged() {
        applyInsets()
    }

    private func applyInsets() {
        guard let view = scrollView else { return }
        let adoptEnd = adoptEndOnNextInsetChange
        adoptEndOnNextInsetChange = false
        let viewInsets = view.safeAreaInsets
        let target = UIEdgeInsets(top: max(pageInsets.top - viewInsets.top, 0),
                                  left: max(pageInsets.left - viewInsets.left, 0),
                                  bottom: max(pageInsets.bottom - viewInsets.bottom, 0),
                                  right: max(pageInsets.right - viewInsets.right, 0))
        let current = view.contentInset
        let changed = abs(current.top - target.top) > 0.5
            || abs(current.left - target.left) > 0.5
            || abs(current.bottom - target.bottom) > 0.5
            || abs(current.right - target.right) > 0.5
        guard changed else { return }
        // Who moved the page when the composer/keyboard changed the inset:
        // the before/after offset and inset are the only record of the
        // "page jumped instead of scrolling" report (device 2026-11-15).
        let diagnosticOffsetBefore = view.contentOffset.y
        defer {
            inputs.onMoverEvent?("inset", [
                "insetBefore": String(format: "%.1f", current.bottom),
                "insetAfter": String(format: "%.1f", target.bottom),
                "offsetBefore": String(format: "%.1f", diagnosticOffsetBefore),
                "offsetAfter": String(format: "%.1f", view.contentOffset.y),
            ])
        }
#if AA_TIMELINE_PROBE
        let offsetBefore = view.contentOffset
        let insetBefore = current
        defer {
            AnchorDeviceProbe.shared.recordApply(
                proxyBottom: pageInsets.bottom,
                inherited: UIView.inheritedAnimationDuration,
                insetBefore: insetBefore, insetAfter: view.contentInset,
                offsetBefore: offsetBefore, offsetAfter: view.contentOffset)
        }
#endif
        var following = state.placement == .end
            && state.motion != .dragging && state.motion != .coasting
        // A bottom inset change (keyboard show/hide, composer growth) moves
        // the bottom target. When the viewport was resting on the bottom
        // before the change (`adoptEnd`, taken from the pre-change viewport),
        // keep following it even if another update flipped the placement to
        // `.reading` during the transition (device reports 2026-10-31 06:26
        // and 06:44: the page stayed mid-air after the keyboard collapsed,
        // and the keyboard rise moved the page 302 pt late in two steps).
        if !following, adoptEnd, abs(target.bottom - current.bottom) > 0.5 {
            state.placement = .end
            following = true
        }
        if !following {
            let offset = view.contentOffset
            isApplying = true
            view.contentInset = target
            if view.contentOffset != offset {
                view.setContentOffset(offset, animated: false)
            }
            isApplying = false
            return
        }
        stopMover()
        if state.motion == .easing || state.motion == .flying {
            state.motion = .resting
        }
        let top = target.top + viewInsets.top
        let bottom = target.bottom + viewInsets.bottom
        let destination = bottomTarget(topInset: top, bottomInset: bottom)
        let needsMove = abs(view.contentOffset.y - destination) > 0.5
        let shrinking = target.bottom < current.bottom - 0.5
        let ambient = UIView.inheritedAnimationDuration > 0.01
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
            || UIAccessibility.isVoiceOverRunning
        let apply = { [weak self, weak view] in
            guard let self, let view else { return }
            self.isApplying = true
            if shrinking && needsMove {
                view.setContentOffset(CGPoint(x: view.contentOffset.x, y: destination),
                                      animated: false)
                view.contentInset = target
            } else {
                view.contentInset = target
                if needsMove {
                    view.setContentOffset(CGPoint(x: view.contentOffset.x, y: destination),
                                          animated: false)
                }
            }
            self.isApplying = false
        }
        if ambient || reduceMotion {
            apply()
        } else {
            UIView.animate(withDuration: 0.24, delay: 0,
                           usingSpringWithDamping: 1,
                           initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                apply()
            }
        }
    }

    // MARK: - Events

    func viewportChanged() {
        // Seed the content-height baseline at the opening landing so the
        // first post-landing scroll event can tell a content change from a
        // hand.
        lastObservedContentHeight = inputs.contentHeight()
        perform(.viewportChanged)
    }

    /// Bounds changed (rotation, split view) without an inset change: only a
    /// following page re-resolves; a reading page keeps its offset.
    func containerChanged() {
        if state.placement == .end { placeDirect() }
    }

    /// `disarmBottom` semantics: pin the live viewport as the reading anchor
    /// and stop any motion (a history request must not fight a follow).
    func adoptReadingPlacement() {
        stopMover()
        if state.motion == .easing || state.motion == .flying {
            state.motion = .resting
        }
        guard let view = scrollView,
              let anchor = inputs.readingAnchor(view.contentOffset.y) else { return }
        state.placement = .reading(id: anchor.id, offsetIntoRow: anchor.offsetIntoRow)
    }

    /// A history page is about to be inserted. Pin the reader's row/offset as
    /// the single placement and stop any remaining motion; the page's height
    /// changes then re-resolve that placement directly (official
    /// `Placement.reading(RowID, offsetIntoRow)`).
    func beginHistoryPaging(anchorID: String? = nil, offsetIntoRow: CGFloat = 0) {
        isHistoryPaging = true
        if let anchorID {
            stopMover()
            if state.motion == .easing || state.motion == .flying {
                state.motion = .resting
            }
            state.placement = .reading(id: anchorID, offsetIntoRow: offsetIntoRow)
        } else {
            adoptReadingPlacement()
        }
    }

    /// Recompute the reading anchor from the current layout and write it
    /// without a spring. Called from history apply/height changes; nil means
    /// the anchor row left the window, so this tick leaves the offset alone
    /// (official nil placement target).
    func enforceReadingPlacement() {
        guard let view = scrollView else { return }
        guard case .reading = state.placement else { return }
        guard let target = state.placement.target(in: geometry()) else {
#if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteHistory(
                "driver enforce target=nil pos=\(view.contentOffset.y) "
                + "placement=\(state.placement)")
#endif
            return
        }
#if AA_TIMELINE_PROBE
        // Only a write during the paging path is worth a line: a no-op
        // resolution, or the post-apply reducer's own corrections, would
        // otherwise flood the ring and push out the request/apply sequence.
        if isHistoryPaging, abs(target - view.contentOffset.y) > 0.5 {
            TimelineProbeStore.shared.noteHistory(
                "driver enforce target=\(target) pos=\(view.contentOffset.y) "
                + "delta=\(target - view.contentOffset.y)")
        }
#endif
        stopMover()
        if state.motion != .resting { state.motion = .resting }
        writeOffset(target)
    }

    func endHistoryPaging() {
        guard isHistoryPaging else { return }
        enforceReadingPlacement()
        isHistoryPaging = false
    }

    /// The history settle window's late correction: keep the rebound reading
    /// placement and ease to it with the content spring instead of placing it
    /// in one frame. A late measurement above the anchor can move the page by
    /// hundreds of points; the instant `enforceReadingPlacement` write read as
    /// a jump (device report 2026-10-31 02:54: a page landed, then settle moved
    /// the offset +497 in a single frame). The official model answers every
    /// `rowMeasured` through the Mover.
    func easeSettledHistoryPlacement() {
        isHistoryPaging = false
        guard case .reading = state.placement else { return }
        guard state.motion != .dragging, state.motion != .coasting else { return }
        guard state.placement.target(in: geometry()) != nil else { return }
        pendingContentMove = true
        startMover()
    }

    /// Set while the controller lands content parked through a drawer/tab
    /// transition: that is the page's own content arriving, not growth to
    /// follow, so an end-placed page takes it in one write.
    private var landsContentInstantly = false

    /// Lands parked content without the `content` spring. The window that
    /// waited out the drawer (the rest of a first paint, a coalesced
    /// replacement) grew the content by tens of thousands of points, and the
    /// follow glided through all of it right after the drawer settled (b1917:
    /// 27,780 / 57,392 / 62,403 pt springs; b1915 the same).
    func landContentInstantly(_ body: () -> Void) {
        landsContentInstantly = true
        body()
        landsContentInstantly = false
        guard state.placement == .end,
              state.motion != .dragging, state.motion != .coasting else { return }
        if mover.isRunning {
            stopMover()
            state.motion = .resting
        }
        placeDirect()
    }

    func contentChanged() {
#if AA_TIMELINE_PROBE
        AnchorDeviceProbe.shared.recordMover(
            "contentChanged", spring: "-",
            target: state.placement.target(in: geometry()) ?? -1,
            position: scrollView?.contentOffset.y ?? -1,
            motion: String(describing: state.motion))
#endif
        lastObservedContentHeight = inputs.contentHeight()
        let now = CACurrentMediaTime()
        if state.placement == .end, let target = state.placement.target(in: geometry()) {
            // A row inserted under a following reader is first laid out with
            // its estimated height and corrected a frame or two later. That
            // correction can shrink the target inside the same insert
            // (device 2026-11-15 01:33:03: +53 → +2 → +49 in 44 ms); chasing
            // the intermediate value made the Mover declare arrival 2 pt in
            // and stall. Keep the last target instead; the next content
            // change carries the settled height.
            if let previous = lastContentTarget,
               target < previous - 0.5,
               now - lastContentTargetAt < 0.15 {
                return
            }
            lastContentTarget = target
            lastContentTargetAt = now
        }
        if isHistoryPaging {
            enforceReadingPlacement()
            return
        }
        if landsContentInstantly, state.placement == .end {
            placeDirect()
            return
        }
        if !didReportOpeningArrival {
            // The opening visit's first content belongs to the opening
            // landing, not to a follow: the window mounts above its newest
            // rows and must arrive instantly. Animating it glided the whole
            // page up while the sidebar closed — the "page moves up when a
            // session opens" report (pp 2026-11-15; b1224 cold open: a 645 pt
            // `content` spring started 30 ms after the rows landed).
            placeDirect()
            return
        }
        // Content growth follows with the short content spring (official
        // collection-view insert feel); only an explicit scroll request uses
        // the 0.4 s ease/fly.
        pendingContentMove = true
        perform(.contentChanged)
    }

    func readerBeganDragging() {
        // The reader owns the viewport from this point; a slow history page
        // must not keep the initial anchor. A send's sticky follow ends here:
        // once the reader scrolls, new content must not pull the page back.
        isHistoryPaging = false
        stickyFollow = false
        guard let anchor = currentAnchor() else { return }
        perform(.readerBeganDragging(id: anchor.id, offsetIntoRow: anchor.offsetIntoRow))
    }

    func readerLifted(willCoast: Bool) {
        guard let anchor = currentAnchor() else {
            perform(.readerLifted(willCoast: willCoast, atEnd: isAtEnd(),
                                  id: nil, offsetIntoRow: 0))
            return
        }
        perform(.readerLifted(willCoast: willCoast, atEnd: isAtEnd(),
                              id: anchor.id, offsetIntoRow: anchor.offsetIntoRow))
    }

    func coastingEnded() {
        guard let anchor = currentAnchor() else {
            perform(.coastingEnded(atEnd: isAtEnd(), id: nil, offsetIntoRow: 0))
            return
        }
        perform(.coastingEnded(atEnd: isAtEnd(),
                               id: anchor.id, offsetIntoRow: anchor.offsetIntoRow))
    }

    /// The scroll view moved while no finger was down and the driver did not
    /// write it — UIKit's own safe-area/layout adjustment (official
    /// `scrolledWithoutAHand`). The driver's own writes set `isApplying`.
    func scrolledWithoutAHand() {
        guard state.hasLanded else { return }
        let previousOffset = lastObservedOffset
        let previousHeight = lastObservedContentHeight
        let liveOffset = scrollView?.contentOffset.y ?? 0
        let liveHeight = inputs.contentHeight()
        if let previous = lastObservedOffset,
           !mover.isRunning, !isApplying,
           abs(liveOffset - previous) > 8 {
            inputs.onMoverEvent?("scroll", [
                "position": String(format: "%.1f", liveOffset),
                "previous": String(format: "%.1f", previous),
                "contentH": String(format: "%.1f", liveHeight),
                "placement": String(describing: state.placement),
            ])
        }
        lastObservedOffset = liveOffset
        lastObservedContentHeight = liveHeight
        guard !isApplying, state.motion != .dragging, state.motion != .coasting else { return }
        if mover.isRunning {
            // A UIKit layout correction moved the page under the Mover. Adopt
            // the live position; the next tick continues from there.
            mover.reseed(at: scrollView?.contentOffset.y ?? mover.position,
                         keepsVelocity: mover.spring == .fly && !moverIsContent)
            return
        }
        if isHistoryPaging {
            // The in-flight page owns the reading placement until its apply
            // resolves it. A layout correction during that wait moves the
            // offset without a hand; re-binding the placement to whatever row
            // is under the top edge loses the page's anchor and makes the
            // apply's correction a no-op (device 2026-10-31 13:46: a 37→57
            // page prepended 49,859 pt above the anchor and the viewport
            // stayed at the new page's top).
            return
        }
        if state.placement == .end, stickyFollow {
            // A send pins the page to the bottom: a handless layout correction
            // (working row → tool row, estimated heights) must not flip the
            // placement to `.reading`. Do not start a motion here —
            // `contentChanged` owns the follow, and starting one per
            // correction read as several separate steps instead of one
            // natural growth (pp 2026-11-15).
            return
        }
        guard let anchor = currentAnchor() else { return }
        // Resting at the bottom is `.end`, whatever earlier event left the
        // model in `.reading` (a lift a hair above the bottom, a restore, a
        // missed coasting-end). Without this, a handless layout nudge at the
        // bottom is read as reader intent: the placement stays `.reading`,
        // the 16–26 pt shift sticks, and only a later return flight puts the
        // page back (pp 2026-11-26: the page moved a little while parked at
        // the bottom; the mover log shows `previous` 120897.7 — 0.3 pt from
        // the bottom — with a reading placement, then 120877.0). Snap the
        // artifact away before it is drawn. VoiceOver's three-finger scroll
        // is the one handless move that is reader intent; it keeps the
        // tolerance path below.
        let previousAtEnd = previousOffset.map {
            geometry().isAtEnd(offset: $0,
                               displayScale: scrollView?.traitCollection.displayScale ?? 1)
        } ?? false
        if previousAtEnd, state.placement != .end, !UIAccessibility.isVoiceOverRunning {
            perform(.scrolledWithoutAHand(atEnd: true, id: anchor.id,
                                          offsetIntoRow: anchor.offsetIntoRow))
            placeDirect()
            return
        }
        // While the page follows `.end`, a handless move is a layout artifact —
        // the content height changed under the page, a Mover's final settle —
        // not the reader. Reading it as a reader scroll flipped the placement
        // to `.reading`, and every later follow was refused: a background-task
        // wake-up's working row and its reply never scrolled into view
        // (pp 2026-11-15; b1221 log 06:36:22 / 06:41:38 both flipped end →
        // reading while the content was growing). A real reader scroll arrives
        // through the drag/coast events above, and VoiceOver moves a
        // screenful, well past the tolerance.
        let absorbed = TimelineHandlessScroll.staysFollowing(
            placement: state.placement,
            previousOffset: previousOffset,
            liveOffset: liveOffset,
            contentHeightChanged: previousHeight.map { abs(liveHeight - $0) > 0.5 } ?? false)
        perform(.scrolledWithoutAHand(atEnd: absorbed || isAtEnd(),
                                      id: anchor.id, offsetIntoRow: anchor.offsetIntoRow))
    }

    /// Stops any Mover motion where it is (approval presented, drawer moves).
    func haltMotion() {
        stopMover()
        if state.motion == .easing || state.motion == .flying {
            state.motion = .resting
        }
    }

    /// Pins the page to the bottom after a send. Any reader gesture clears
    /// it (see `readerBeganDragging`).
    func beginStickyFollow() {
        stickyFollow = true
    }

    /// A page's first snapshot under a moving drawer: write the end offset
    /// now, without the mover (suspended) or the reducer's event path. The
    /// settle's `placeDirect` re-asserts the same placement.
    /// Pins a partial first paint (the bottom units built under a moving
    /// drawer) to the end without reporting the opening arrival. Reporting it
    /// here made the settle-time landing of the whole window read as content
    /// growth, and the driver glided through it with the `content` spring
    /// (b1915: a 24,082 pt and a 57,392 pt spring right after the drawer
    /// settled). The arrival belongs to the whole window's landing.
    func placeEndImmediately() {
        state.placement = .end
        guard let target = state.placement.target(in: geometry()) else { return }
        writeOffset(target)
    }

    func requestEnd(animated: Bool) {
        isHistoryPaging = false
        perform(.askedForEnd(animated: animated))
    }

    func requestStart() {
        guard let first = inputs.firstRowID(), state.motion != .dragging else { return }
        // Official `askedForStart` is the same motion as back-to-bottom: jump
        // to one viewport short, then the 0.36 s / 0.15 fly (CANONICAL
        // 05 §9, 10 "状态栏回顶"). The three-screen glide flew three times
        // the distance in the same 0.36 s and read as a rush, not the
        // official settle (user 2026-12-03 10:29).
        fullDistanceMotion = false
        perform(.askedForStart(id: first))
    }

    func windowReplaced(readerTookOver: Bool) {
        perform(.windowReplaced(readerTookOver: readerTookOver))
    }

    func interactionPresentedChanged(_ presented: Bool) {
        guard isInteractionPresented != presented else { return }
        isInteractionPresented = presented
        let anchor = currentAnchor()
        // A page in `.end` placement is bottomed even while the layout still
        // owes it a few points: the card's dock inset and its anchored row
        // land in one update. Halting that in-flight follow is the b1264 bug
        // this `atEnd` was added for, one frame wider — the b1266 log still
        // shows the +64 follow with no `arrived` and the return control
        // appearing under the card (pp 2026-11-16).
        perform(.interactionPresentedChanged(presented: presented,
                                             atEnd: TimelineInteractionFollow.keepsFollowing(
                                                 placement: state.placement,
                                                 liveAtEnd: isEffectivelyAtEnd()),
                                             id: anchor?.id,
                                             offsetIntoRow: anchor?.offsetIntoRow ?? 0))
    }

    /// Live "resting on the bottom" verdict with the product's dead zone. The
    /// return control tolerates 16 pt of remaining travel; an approval that
    /// arrives while the page sits within 8 pt of the bottom is a bottomed-out
    /// page that must keep following — the residual comes from the inset and
    /// the anchored row landing in two steps, not from the reader.
    private func isEffectivelyAtEnd(tolerance: CGFloat = 8) -> Bool {
        guard let view = scrollView else { return false }
        let target = bottomTarget(topInset: view.adjustedContentInset.top,
                                  bottomInset: view.adjustedContentInset.bottom)
        return view.contentOffset.y >= target - tolerance
    }

    func navigationSuspendedChanged(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        perform(.navigationSuspendedChanged(suspended: suspended))
    }

    func setSuspended(_ suspended: Bool) {
        isSuspended = suspended
    }

    // MARK: - Reducer plumbing

    /// A coast that only moves the offset inside the same reading row changes
    /// the placement once per frame; the trail wants flips between kinds or
    /// rows (b1905: 69–81 `timeline.anchor.placement` lines a second, each
    /// paying three `String(describing:)` on the scroll path).
    private static func reportsPlacementChange(
        from old: TimelineAnchorPlacement,
        to new: TimelineAnchorPlacement,
        event: TimelineAnchorEvent
    ) -> Bool {
        guard case .scrolledWithoutAHand = event,
              case let .reading(oldID, _) = old,
              case let .reading(newID, _) = new else { return true }
        return oldID != newID
    }

    private func perform(_ event: TimelineAnchorEvent) {
        let previousPlacement = state.placement
        let reduction = TimelineAnchorReducer.reduce(state, event)
        state = reduction.state
        if state.placement != previousPlacement,
           Self.reportsPlacementChange(from: previousPlacement, to: state.placement, event: event) {
            inputs.onPlacementChanged?(
                String(describing: previousPlacement),
                String(describing: state.placement),
                String(describing: event))
        }
        if reduction.action != .move { pendingContentMove = false }
        switch reduction.action {
        case .none:
            break
        case .halt:
            stopMover()
        case .placeDirect:
            stopMover()
            placeDirect()
        case .move:
            startMover()
        }
    }

    /// Resolves the placement and writes it in the current transaction.
    /// A row that is no longer in the window repairs the placement from the
    /// live viewport instead of jumping.
    private func placeDirect() {
        guard let view = scrollView else { return }
        guard let target = state.placement.target(in: geometry()) else {
            repairPlacement()
            return
        }
        // The one offset write that leaves no other trace: `placeDirect` moves
        // the page without a mover event, so a content change that lands here
        // looks like "the content moved and nothing wrote the offset" in an
        // exported log (b2046, 2026-12-06 09:27:51: rows 931→932 and two rows
        // measured at 1.1 s with no mover and no settle.offset line).
        if ClientDiagnosticsLog.shared.isEnabled {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.offset.write",
                detail: ["cause": "placeDirect",
                         "from": String(format: "%.1f", view.contentOffset.y),
                         "to": String(format: "%.1f", target),
                         "contentH": String(format: "%.1f", inputs.contentHeight()),
                         "end": state.placement == .end ? "1" : "0",
                         "arrival": didReportOpeningArrival ? "1" : "0",
                         "motion": String(describing: state.motion)])
        }
        writeOffset(target)
        // An empty window is trivially "at the bottom": reporting the opening
        // arrival there let the first real content animate in as a follow
        // (b1226 cold open: a 645 pt `content` spring right after the rows
        // landed). The arrival is the first landing over real content.
        if state.placement == .end, !didReportOpeningArrival, isAtEnd(),
           inputs.contentHeight() > 0 {
            didReportOpeningArrival = true
            inputs.onBottomArrived?()
        }
    }

    private func repairPlacement() {
        guard let view = scrollView else { return }
        guard let anchor = inputs.readingAnchor(view.contentOffset.y) else {
            state.placement = .end
            return
        }
        state.placement = .reading(id: anchor.id, offsetIntoRow: anchor.offsetIntoRow)
    }

    private func startMover() {
        // Consume the content flag for this motion whatever branch runs; a
        // later explicit request must not inherit it.
        let contentMove = pendingContentMove
        pendingContentMove = false
        let fullDistance = fullDistanceMotion
        fullDistanceMotion = false
        guard let view = scrollView else { return }
        guard let target = state.placement.target(in: geometry()) else {
            repairPlacement()
            return
        }
        if UIAccessibility.isReduceMotionEnabled || UIAccessibility.isVoiceOverRunning {
            // Official conditions: no sprung motion under Reduce Motion or
            // VoiceOver; the placement is resolved directly.
            writeOffset(target)
            state.motion = .resting
            return
        }
        let current = view.contentOffset.y
        let visible = TimelineOffsetTarget.visibleHeight(
            containerHeight: view.bounds.height,
            topInset: view.adjustedContentInset.top,
            bottomInset: view.adjustedContentInset.bottom)
        // Official `0x1019df668` / `0x1019df974`: every ANIMATED placement is a
        // fly (`Spring(0.36, bounce 0.15)`, pre-placed one viewport short for
        // longer jumps). The 0.4 s ease is only the streaming catch-up
        // (`0x1019deecc`), never an explicit return — using it here made a
        // short back-to-bottom read slow and soft (pp 2026-10-28).
        let spring = contentMove
            ? TimelineSpringFollow.Spring.content
            : TimelineSpringFollow.Spring.fly
        if mover.isRunning, moverPlacement == state.placement {
            // Same motion, new destination: retarget without restarting the
            // spring (a restart on every height change would jitter). Content
            // growth that keeps arriving (streaming) follows with the plain
            // 0.4 s ease and no 1:1 pace — pp found that smoother than the
            // chunk-by-chunk shifts. An explicit motion is never re-timed by
            // a stream flush. This must outrank the dead band below, where a
            // live stream keeps a sub-pixel gap while the motion stays alive.
            if contentMove, moverIsContent {
                // A second height change inside the same insert (working row,
                // tool row, estimated-height correction — 13–40 ms apart on
                // device) keeps the crisp content spring. Only a stream whose
                // next chunk arrives later than this window earns the 0.4 s
                // catch-up; retargeting every follow made the "正在处理中"
                // row take 0.53 s to settle (device 2026-11-15 02:39:39).
                let continuingStream = CACurrentMediaTime() - moverStartedAt > 0.1
                let wanted: TimelineSpringFollow.Spring =
                    continuingStream ? .ease : .content
                let changed = mover.spring != wanted
                mover.retarget(spring: wanted, usesPace: false)
                if changed {
                    reportMover("retarget", spring: wanted, target: target,
                                position: mover.position, contentMove: contentMove)
                }
            } else if !contentMove {
                let changed = mover.spring != spring
                mover.retarget(spring: spring)
                if state.motion == .easing, spring == .fly {
                    state.motion = .flying
                }
                if changed {
                    reportMover("retarget", spring: spring, target: target,
                                position: mover.position, contentMove: contentMove)
                }
            }
#if AA_TIMELINE_PROBE
            AnchorDeviceProbe.shared.recordMover(
                "retarget", spring: spring == .fly ? "fly" : "ease",
                target: target, position: mover.position,
                motion: String(describing: state.motion))
#endif
            return
        }
        guard TimelineSpringFollow.shouldMove(
            target: target, current: current,
            displayScale: view.traitCollection.displayScale) else {
            state.motion = .resting
            return
        }
        if mover.isRunning {
            // Different placement: start a new motion so the Pace shift cannot
            // mistake the placement jump for content growth.
            stopMover()
        }
        // A scroll-to-top keeps the full distance so the reader can see the
        // whole list travel. Every other long jump keeps the official
        // one-viewport pre-placement — but only an explicit return: it is
        // the reader's own command and the official motion is a jump plus a
        // screen glide. A content-driven follow must ease from wherever the
        // reader is; pre-placing it wrote the offset one screen above the
        // bottom in a single frame, which read as a teleport mid-scroll
        // (pp 2026-11-26; the mover log's content starts all showed
        // `position = target − 645`).
        let preplaced: CGFloat
        if contentMove {
            preplaced = current
        } else if fullDistance {
            // The scroll-to-top shows travel, but not tens of thousands of
            // points of it: b1927 flew 5k–38k pt through rows that had never
            // been built, hitching up to 105 ms and showing blank frames.
            // Keep the last few screens of the glide; beyond that, jump.
            preplaced = TimelineSpringFollow.cappedFullDistanceStart(
                target: target, current: current, visibleHeight: visible)
        } else {
            preplaced = TimelineSpringFollow.preplacedOffset(
                target: target, current: current, visibleHeight: visible)
        }
        if abs(preplaced - current) >= pixel {
            writeOffset(preplaced)
            // The jump lands a screen of rows that were not on screen. Build
            // them now, inside the jump's own frame, instead of letting the
            // collection's layout pass realize them in the commit of the
            // fly's first step: that frame then missed its deadline and the
            // return showed the jump, one frame with no motion, then the
            // glide — both back-to-bottom taps in b1947. The jump frame is a
            // discontinuity anyway; a late jump frame is invisible, a stalled
            // first glide frame is not. Content follows never pre-place.
            //
            // Realizing them measures them, and those first heights move the
            // rows below from inside the same pass; settle until every
            // visible cell sits on its frame, or the jump frame shows a
            // measured row over an unmoved neighbour (`timeline.row.overlap
            // source=explicit-return`). The Mover starts from the settled
            // offset (a row above the top grows upward during a fly).
            //
            // The settle's own offset corrections belong to this jump, not to
            // the reader: outside `isApplying` they reached
            // `scrolledWithoutAHand` before the Mover ran, which rebound the
            // placement to the row under the top edge, and the first tick
            // read that as the target and reported `arrived` in place. The
            // first back-to-top from the bottom jumped one screen short of
            // the top and stopped there (b1950, 2026-12-04 03:14: start
            // target -113, arrived position 505 target 505).
            if !contentMove {
                let wasApplying = isApplying
                isApplying = true
                layoutRealizedRows()
                isApplying = wasApplying
                lastObservedOffset = view.contentOffset.y
                lastObservedContentHeight = inputs.contentHeight()
            }
        }
        mover.start(at: view.contentOffset.y, spring: spring, usesPace: !contentMove)
        moverPlacement = state.placement
        moverIsContent = contentMove
        moverStartedAt = CACurrentMediaTime()
        reportMover("start", spring: spring, target: target,
                    position: view.contentOffset.y, contentMove: contentMove)
#if AA_TIMELINE_PROBE
        AnchorDeviceProbe.shared.recordMover(
            "start", spring: spring == .fly ? "fly" : "ease",
            target: target, position: view.contentOffset.y,
            motion: String(describing: state.motion))
#endif
#if DEBUG
        debugMoveStarts += 1
#endif
        state.motion = spring == .fly ? .flying : .easing
        startLink()
    }

    private func layoutRealizedRows() {
        if let settle = inputs.settleLayout {
            settle()
        } else {
            scrollView?.layoutIfNeeded()
        }
    }

    private func springLabel(_ spring: TimelineSpringFollow.Spring) -> String {
        if spring == .content { return "content" }
        if spring == .fly { return "fly" }
        return "ease"
    }

    private func reportMover(_ action: String,
                             spring: TimelineSpringFollow.Spring,
                             target: CGFloat,
                             position: CGFloat,
                             contentMove: Bool) {
        inputs.onMoverEvent?(action, [
            "spring": springLabel(spring),
            "target": String(format: "%.1f", target),
            "position": String(format: "%.1f", position),
            "delta": String(format: "%.1f", target - position),
            "trigger": contentMove ? "content" : "explicit",
        ])
    }

    private func startLink() {
        guard link == nil else { return }
        // No baseline yet: the first tick steps one display frame (see
        // `tick`). Measuring it from the request's wall clock instead made
        // the first step depend on where in the frame the tap and the jump's
        // layout landed.
        lastTick = 0
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        let maxFPS = max(60, screenMaxFPS())
        // Ask for the panel's top rate during a motion. `preferred: 0` left
        // the choice to the system inside the range, which may settle a
        // ProMotion panel at the 60 Hz floor or switch rates mid-glide (the
        // user's "dropped frames during the glide" on a 120 Hz device).
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: Float(maxFPS) / 2, maximum: Float(maxFPS), preferred: Float(maxFPS))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func screenMaxFPS() -> Int {
        scrollView?.window?.screen.maximumFramesPerSecond ?? 60
    }

    /// `logsStop`: report an interrupted motion to the diagnostics log. A
    /// `start` with no `arrived` read as a visible glide in b1920's log
    /// (Fo4Ve: start delta 60879, then the next record already at 61859),
    /// when `landContentInstantly` had cut it in the same call. Arrival
    /// passes false; it has its own `arrived` record.
    private func stopMover(logsStop: Bool = true) {
        moverIsContent = false
        if logsStop, mover.isRunning {
            inputs.onMoverEvent?("stop", [
                "spring": springLabel(mover.spring),
                "position": String(format: "%.1f", mover.position),
                "motion": String(describing: state.motion),
            ])
        }
#if AA_TIMELINE_PROBE
        if mover.isRunning {
            AnchorDeviceProbe.shared.recordMover(
                "stop", spring: "-", target: 0, position: mover.position,
                motion: String(describing: state.motion))
        }
#endif
        mover.stop()
        moverPlacement = nil
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let view = scrollView, mover.isRunning else {
            stopMover()
            return
        }
        guard !isSuspended else {
            stopMover()
            state.motion = .resting
            return
        }
        // Step by the link's own frame-to-frame presentation time, not the
        // callback's wall clock: the callback lands at a varying point inside
        // the frame, and that jitter made equal frames take unequal steps.
        let now = link.targetTimestamp
        // First tick of a motion: advance exactly one frame of this link, so
        // the glide moves on the first frame after the jump.
        let dt = lastTick > 0 ? now - lastTick : now - link.timestamp
        lastTick = now
        if abs(view.contentOffset.y - mover.position) > 1 {
            // A layout pass moved the page between ticks; continue from the
            // live offset instead of overwriting it with the stale integral.
            mover.reseed(at: view.contentOffset.y,
                          keepsVelocity: mover.spring == .fly && !moverIsContent)
        }
        let target = state.placement.target(in: geometry()) ?? view.contentOffset.y
        let step = mover.step(target: target, dt: dt,
                              displayScale: view.traitCollection.displayScale)
        // A content follow stays in range (see `writeOffset`: its overshoot
        // past the bottom rang twice, 2026-10-31). An explicit fly is the
        // reader's own back-to-top / back-to-bottom: the official spring
        // (bounce 0.15) carries ~4 pt past the edge and settles back over ~10
        // frames — sub-pixel tracking of both official recordings
        // (2026-12-03 11:20) shows it at the top and at the bottom. The
        // slack still bounds it to one viewport.
        writeOffset(step.position, allowSlack: mover.spring == .fly && !moverIsContent)
        // Each glide frame of an explicit fly brings rows in through an edge.
        // Lay them out (and let their first heights land) now, in this
        // frame, rather than in the commit, where the rows they move would
        // only follow one frame later. A layout correction here moves the
        // offset; the next tick reseeds from it with the fly's velocity.
        if mover.spring == .fly, !moverIsContent { layoutRealizedRows() }
        if step.arrived {
            inputs.onMoverEvent?("arrived", [
                "spring": springLabel(mover.spring),
                "position": String(format: "%.1f", step.position),
                "target": String(format: "%.1f", target),
                "placement": String(describing: state.placement),
            ])
            stopMover(logsStop: false)
            state.motion = .resting
            perform(.arrived)
            if state.placement == .end {
                didReportOpeningArrival = true
                inputs.onBottomArrived?()
            }
        }
    }
}
