import SwiftUI
import UIKit
import OSLog

/// Rollback switch for the official-style history anchor. The old
/// `TimelineInsertionOwed` path stays available when this is false; the
/// product path uses the anchor driver's persistent reading placement.
nonisolated enum TimelineHistoryAnchorMode {
    static let defaultsKey = "TimelineHistoryAnchorV2.enabled"
    static var enabled: Bool {
        if let value = UserDefaults.standard.object(forKey: defaultsKey) as? Bool {
            return value
        }
        return true
    }
}

/// File-scope so the diffable data source's `Sendable` section identifier is
/// not inferred as main-actor isolated from the controller class.
nonisolated enum TimelineCollectionSection: Hashable, Sendable {
    case main
}

/// Owns the collection timeline's UIKit side: data source, measurement
/// scheduling, scroll phases, pull state, and the persistent bottom target.
///
/// The layout never measures; this controller measures changed/new items
/// before the snapshot applies, then keeps measuring pending rows off the
/// scroll path and hands each result to the layout. C4/C5 replace the
/// synthetic C3 provider with the chat model and wire the remaining
/// interactions.
@MainActor
final class TimelineCollectionController: UIViewController {
    let layout = TimelineListLayout()
    private(set) var collectionView: UICollectionView!
    /// Session id for the diagnostics trail; set by the content adapter.
    var diagnosticSessionID = ""
    private var dataSource: UICollectionViewDiffableDataSource<TimelineCollectionSection, TimelineListItem>!
    weak var content: TimelineCollectionContentProviding?
    private(set) var measurer: (any TimelineHeightMeasuring)?

    private var currentItems: [TimelineListItem] = []
    /// Bumped on every apply; the layout uses it to prove a height-only
    /// invalidation arrived without a content/structure change.
    private(set) var layoutStructureRevision = 0
    /// Anchor of the history page whose prepend target is installed. The
    /// projection is recomputed after the apply's measurement pass, because
    /// the budgeted pass at request time can leave rows on estimates.
    private var insertionProjection: (anchorRowID: String,
                                      edge: TimelineHistoryLayout.Edge)?
    /// Official-style history paging: the anchor driver owns the offset while
    /// this is true. `historyPageArriving` marks the apply that actually
    /// carries the prepended page, so an unrelated streaming apply cannot end
    /// the mode early.
    private(set) var historyPaging = false
    /// The item the driver pinned for the in-flight history page. The probe
    /// re-reads its screen position before/after each apply so a jump is
    /// attributed to the row the reader was actually looking at.
    private var historyAnchorItemID: String?
    /// The stable reading key. A history page can regroup the whole window,
    /// which changes the anchor item's id even though its rows are still
    /// present; the row id is what survives that regrouping.
    private var historyAnchorRowID: String?
    /// The anchor row's durable order. A prepend can regroup the rows and
    /// rename or absorb the anchor row id, so the order is the fallback that
    /// still identifies the reader's place (b953 t=15.49: the row id left
    /// the window and the compensation was skipped).
    private var historyAnchorOrderSeq: Int?
    /// b1927: the first anchorable item below the history anchor and its
    /// distance from the anchor's top, captured on the pre-apply layout. A
    /// prepend that extends a step run renames the group (`steps:<first>`), so
    /// the anchor item disappears; the item below keeps its id, and placing
    /// it at `into - delta` keeps what the reader sees still (b1926 log:
    /// 8 lost-row rebinds, each off by the old group's height).
    private var historyAnchorSuccessor: (id: String, delta: CGFloat)?
    /// b1927: a near-top auto-load that was due while a page was still
    /// paging/settling. Nothing re-published the viewport after the settle,
    /// so the shot was lost and the reader had to pull (b1926 report 03:48).
    private var olderAutoLoadDeferred = false
    private var olderAutoLoadRetryTask: Task<Void, Never>?
    private var blankCheckScheduled = false
    /// Content offset when the page's anchor was taken; the apply re-pins
    /// only when the reader actually moved since then.
    private var historyBeginOffsetY: CGFloat?
    /// Content height when the page request began; the settled page compares
    /// against it to tell a thin page (folded steps) from a real one.
    private var historyBeginContentHeight: CGFloat = 0
    private var historyPageCycleOpen = false
    /// A status-bar tap that arrived while a page request was in flight. The
    /// page's apply re-pins the reader to its anchor, so starting the fly now
    /// would be overwritten by the reanchor (b1927 08.523: the reader landed
    /// on the new page's top, 6260 pt above what they were reading). It runs
    /// once the page has settled.
    private var pendingScrollToTop = false
    /// The official spinner row's height (`TimelineCollectionOlderPromptRow`:
    /// 8 + 20 + 8 pt).
    private static let olderSpinnerHeight: CGFloat = 36
    private var historyAnchorOffsetIntoRow: CGFloat = 0
    /// The page's layout can keep correcting heights after the snapshot
    /// commits. During that short quiet window the reading anchor is still
    /// re-resolved on every content-height change; without it a correction
    /// above the anchor moves the visible row (device: 115.7 pt).
    private var historyAnchorSettling = false
    private var historySettleTask: Task<Void, Never>?
    /// The reader-intent generation and the anchor's content-space origin when
    /// the settle window opened. The settle only corrects a late measurement,
    /// so it needs both: a newer generation means the reader moved on their
    /// own; an unchanged anchor frame means no measurement moved it.
    private var historySettleGeneration = 0
    private var historySettleAnchorStartY: CGFloat = .nan
    private var historyPageArriving = false
    private var historyInitialFirstRowID: String?
    private var historyPageFirstRowID: String?
    private var historyPagingTimeout: Task<Void, Never>?
    /// At most one snapshot may be in flight. The diffable data source
    /// performs its batch updates asynchronously, while SwiftUI can hand us a
    /// newer item list on a later runloop turn. The layout reads its items
    /// through `currentItems`, so advancing that list before the in-flight
    /// update finishes makes the layout describe a different snapshot than
    /// UIKit is performing: a missing attribute for the reconfigured index
    /// path aborts `dequeueReusableCell` (SIGABRT), and with equal counts it
    /// silently places cells at another snapshot's frames, which is the
    /// overlapping-rows report. Queue the newest request instead.
    private var isPerformingSnapshot = false
    private enum PendingSnapshotUpdate {
        case apply(items: [TimelineListItem], animating: Bool)
        case reconfigure(items: [TimelineListItem])
    }
    private var pendingSnapshotUpdate: PendingSnapshotUpdate?
    /// Items whose assistant body was measured synchronously with TextKit 2.
    /// The same set decides which cell the data source returns, so a row can
    /// never render in the TextKit cell with an estimate height.
    private(set) var documentHeights: [String: CGFloat] = [:]
    private var lastReloadGeneration = Int.min
    private var signatures = TimelineContentSignatures()
    private var measurementPipeline = TimelineMeasurementPipeline(budgetMilliseconds: .max)
    private var pendingApply: (items: [TimelineListItem], animating: Bool)?
    private var pendingMeasurementTask: Task<Void, Never>?
    private var visibleCellSettleTask: Task<Void, Never>?
    /// Keys whose hosting geometry has already reported a height. The official
    /// contract has no re-measure loop: the geometry value is the measurement
    /// (`CANONICAL/05-layout-scroll.md` §2.2). Tracked so the visible-cell
    /// pass only fits a row whose SwiftUI content has not reported yet.
    private var hostedGeometryKeys: [String: TimelineHeightKey] = [:]
    /// The width at which the one-shot first-materialization fit ran for a
    /// hosted row. Official `0x101a39244` self-measures only while
    /// `isMeasured == false`; with the geometry report as the primary path
    /// this fit is only the fallback for a cell whose SwiftUI content has not
    /// completed its first layout pass. At most one per row per width, never
    /// once per snapshot.
    private var hostedFallbackFitWidths: [String: CGFloat] = [:]
    /// A geometry report that arrived while a programmatic return owned the
    /// offset. The old settle path skipped `.animating` for the same reason
    /// (a row correction inside the animation adds a second offset change);
    /// the animation-end pass flushes these in `settleVisibleCellHeightsOnce`.
    private struct PendingHostedReport {
        let key: TimelineHeightKey
        let height: CGFloat
    }
    private var pendingHostedReports: [String: PendingHostedReport] = [:]
    /// b1926: the page's first snapshot landed while it was suspended under
    /// a drawer/tab transition and that transition has not ended yet.
    /// Geometry reports parked in this window land on the next run-loop turn
    /// (`TimelineSuspendedHeightReport`).
    private var firstPaintUnderTransition = false
    /// The page's first paint landed under a moving drawer and
    /// `placeEndImmediately` pinned it to the bottom. The opening mask may
    /// show it now: the settle's landing keeps the same `.end` placement, so
    /// revealing it does not expose the top of the window. Waiting for the
    /// settle left the new session blank for the last 5–8 frames of the
    /// drawer close and popped the rows in at once (b1947).
    var firstPaintRestsAtBottomUnderTransition: Bool {
        guard navigationSuspended, firstPaintUnderTransition,
              isViewLoaded, collectionView != nil,
              anchorDriver?.state.placement == .end else { return false }
        let current = self.viewport
        return current.contentHeight > 0 && current.measuredAtBottom
    }
    private var suspendedHeightLandingScheduled = false
    /// When a hosted row was first seen by a settle pass without a geometry
    /// report. The single first-materialization fit waits for one more layout
    /// opportunity; the cell can still be measuring its pre-layout skeleton on
    /// the first pass (458 probe: 598 → 54 → 598) and there is no second fit
    /// to reject that value.
    private var hostedFallbackFirstSeenAt: [String: TimeInterval] = [:]
    private var cellFrameSyncScheduled = false
    private var visibleCellSettleGeneration = 0
    /// A settle request that arrived while the ladder was between passes. The
    /// running ladder wakes early instead of being cancelled and restarted
    /// (restarting at the streaming frame rate starved every later read).
    private var visibleCellSettleNudged = false
    private var lastPublishedViewport = TimelineViewport()

    private(set) var phase = TimelinePhaseMapping()
    /// True only while a physical reader gesture owns the scroll (drag or
    /// deceleration). A bottom→off-bottom flip caused by a window replacement
    /// or a layout transition is not reader intent; callers that abandon
    /// background work on "the reader left the bottom" must use this flag, not
    /// the raw edge (device report 2026-10-31 08:31: the replacement's own
    /// flip cancelled the latest reconcile and the new reply never landed).
    var isReaderScrolling: Bool { phase.userIsScrolling }
    /// C4: the single content-offset writer (placement state + Mover + inset).
    private var anchorDriver: TimelineAnchorDriver?
    /// Overlap probe for the rare 「点回到底部时最新气泡短暂压住正文」report
    /// (pp 2026-11-16). It runs only between one explicit fly's start and its
    /// arrival, records at most one `timeline.row.overlap` line, and stops
    /// after that. Remove once the root cause is fixed.
    private var flightProbeActive = false
    /// Low-frequency production diagnostics for the update paths this branch
    /// introduced. The probe overlay only exists in the AA_TIMELINE_PROBE
    /// build, so a release build needs its own evidence: which path last
    /// updated an item, how often each path ran, rows stuck at an estimate
    /// height, and a facts-cache reset.
    private var lastUpdatePath: (itemID: String, path: String)?
    private var diagFastHits = 0
    private var diagSnapshotApplies = 0
    private var diagLastFastItem = "-"
    private var diagLastSnapshotReason = "-"
    private var estimateWatch: [String: CFTimeInterval] = [:]
    private var estimateLogged: Set<String> = []
    private var flightProbeLogged = false
    private var flightProbeHeightChanges = 0
    private var flightProbeArmedAt: CFTimeInterval = 0
    private var flightProbeLink: CADisplayLink?
    /// `timeline.mover` scroll entries fire on every layout correction and on
    /// every coasting tick (device: 31–50/s bursts in `log.burst`). One sample
    /// per second still names the correction; later ticks are counted and
    /// reported with the next sample.
    private var lastMoverScrollLogAt: CFTimeInterval = 0
    private var coalescedMoverScrolls = 0
    /// `timeline.bottom.request` is throttled to one line per second: a
    /// streaming follow can ask for the bottom on every response revision,
    /// and the only question is which kind of request ran while the reader
    /// was parked in history (pp 2026-11-26).
    private var lastBottomRequestLogAt: CFTimeInterval = 0
    /// Status-bar taps that never reach `scrollViewShouldScrollToTop`: UIKit
    /// sends the tap only when exactly one on-screen scroll view in the
    /// window has `scrollsToTop` set, and nothing in the app clears it
    /// (2026-12-06: four device logs, one `timeline.scrollToTop` line against
    /// repeated failed taps). Probe: at a drag start, at most every 5 s, list
    /// the window's visible scroll views that claim it; one line when the
    /// set changes, so the rival is named before anything is changed.
    private var scrollToTopRivalSignature: String?
    private var scrollToTopRivalCheckedAt: CFTimeInterval = 0
    private var didStartAnchorDriver = false
    /// A "load latest" return may span a full-window replacement. UIKit
    /// re-anchors a snapshot that replaces every id, and the animated target
    /// was computed against the old content height; the return must be
    /// re-resolved once the new window has laid out (device report 2026-10-23).
    private var windowReplacementReturn = false
    /// Bounds the flag's lifetime when the requested page turns out to be the
    /// same window: an unrelated replacement minutes later must not inherit
    /// the return.
    private var windowReturnToken = 0
    private(set) var olderPull = TimelineHistoryPull(edge: .older)
    private(set) var latestPull = TimelineHistoryPull(edge: .latest)
    private(set) var streamingItemIDs: Set<String> = []

    private(set) var interactionPresented = false
    private var navigationSuspended = false
    /// The tab page is off screen (the shell keeps every visited page
    /// mounted). Snapshot applies park here so a hidden page does not churn
    /// its collection; the return flushes one coalesced generation.
    private var pageHidden = false
    /// Hard precondition for parking: a page that has never applied a
    /// snapshot must land its first one even while hidden, or the switch back
    /// shows a blank page (the `f5da4f032` → `60165f5ed` regression).
    private var hasAppliedSnapshot = false
    private var hiddenFlushWatchdog: DispatchWorkItem?

    /// Applies park for the drawer/tab transition and for a hidden page that
    /// has content on screen. History pages are exempt: their anchor
    /// compensation must land on the frame it was computed for.
    /// A page's first snapshot never parks: a page mounted under the drawer
    /// lands its content during the slide instead of after it.
    private var appliesParked: Bool {
        (navigationSuspended || pageHidden) && hasAppliedSnapshot
    }
    /// Units the first snapshot of a page mounted under a moving drawer
    /// builds; the whole window follows the moment the drawer settles. Enough
    /// to fill a phone screen from the bottom, cheap enough for one frame.
    private static let transitionFirstPaintItems = 12
#if DEBUG
    /// Set by `TimelineAutoRun` only. Never reachable from the product UI.
    private(set) var testGestureState: (tracking: Bool, decelerating: Bool)?
    /// Call sites of offset changes that land while the test gesture is
    /// active. The gate reads this to name the writer when a height
    /// application moves the reader's scroll (gestureFreeze).
    private(set) var debugScrollCallSites: [String] = []
    private var debugScrollLastOffset: CGFloat?
    /// C5 gate counters: reveal frames and whether they were eligible for the
    /// follow, plus the driver's Mover starts.
    private(set) var debugStreamingFrameCalls = 0
    private(set) var debugStreamingFollowEligibleFrames = 0
    var debugStreamingFollowStarts: Int { anchorDriver?.debugMoveStarts ?? 0 }
    var debugIsFollowing: Bool { anchorDriver?.state.placement == .end }
    /// Gate probe for the offset-sensitive scenarios: which placement/motion
    /// the driver holds and whether its Mover is travelling right now.
    var debugAnchorState: String {
        guard let driver = anchorDriver else { return "no-driver" }
        return String(describing: driver.state)
    }
    var debugMoverRunning: Bool { anchorDriver?.debugMoverRunning ?? false }
    func clearDebugScrollCallSites() {
        debugScrollCallSites.removeAll()
        debugScrollLastOffset = nil
    }
#endif
    /// Commands that arrive while the drawer owns navigation. The old state
    /// machine refused the native command but kept the intent; resume replays
    /// it exactly once instead of silently dropping a pending/approval return.
    private var suspendedBottomRequest: (animated: Bool, forced: Bool, source: String, at: CFTimeInterval)?
    /// A bottom request that arrived with the reader's finger on the list.
    /// Official `askedForEnd` is ignored while dragging (part-ag §1.7);
    /// replay it when the gesture ends instead of starting a spring that
    /// would fight the finger.
    private var pendingGestureBottomRequest: (animated: Bool, forced: Bool, generation: Int, source: String, at: CFTimeInterval)?
    private var suspendedOpeningRequest = false
    private var lastContainerHeight: CGFloat = 0
    /// The old path passed `nil` to `withAnimation` under Reduce Motion, so a
    /// return landed immediately. The wrapper forwards the environment value.
    private var reduceMotion = false
    private var didMarkActivation = false
    private static let log = Logger(subsystem: "agents.anywhere", category: "timeline")

    /// Probe-only timeline history trace. The parameter is an autoclosure so
    /// shipping builds do not pay for string interpolation, and the probe
    /// store is never referenced outside `AA_TIMELINE_PROBE`.
    private func probeHistory(_ text: @autoclosure () -> String) {
        let line = text()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteHistory(line)
#endif
        // History paging is rare (one line per page step), and the device
        // log had no record of how a page's anchor was kept or lost when the
        // reader saw the page jump (b1923 22:47). Ship the anchor trail.
        guard line.hasPrefix("begin") || line.hasPrefix("reanchor")
            || line.hasPrefix("apply ")
            || line.hasPrefix("end") || line.hasPrefix("settle") else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.history.anchor",
            sessionID: diagnosticSessionID,
            detail: ["line": String(line.prefix(400))],
            dedupe: false)
    }

    /// Pull inputs. C5 sets these from the real prompt visibility and session
    /// flags; the C3 gate drives them directly.
    var olderPromptVisible = false
    var latestPromptVisible = false
    var canLoadOlder = false
    var canLoadLatest = false
    var onLoadOlder: (() -> Void)?
    var onLoadLatest: (() -> Void)?
    /// The status-bar tap asked for the top. The bridge ends the opening claim
    /// (a reader who chose a position is never moved by a window change).
    var onReaderScrollToTop: (() -> Void)?
    /// Viewport-driven paging. Reaching the top edge starts one older page;
    /// reaching the bottom of a history window starts one latest page. Both
    /// are one-shot per edge so a failed page cannot spin on every frame.
    var onNeedsOlder: (() -> Void)? {
        didSet { if onNeedsOlder != nil { pagingPolicy.noteViewportLeftTop() } }
    }
    var onNeedsLatest: (() -> Void)? {
        didSet { if onNeedsLatest != nil { latestAutoLoadArmed = true } }
    }

    var onPhaseChanged: ((TimelinePhaseMapping.Transition) -> Void)?
    var onViewportChanged: ((TimelineViewport) -> Void)?
    var onContentHeightChanged: ((CGFloat) -> Void)?
    /// Fires whenever the measured viewport reaches the bottom. The product
    /// wrapper uses it to release the cold-load mask on a real arrival instead
    /// of on the apply completion (which can precede the first layout).
    var onBottomArrived: (() -> Void)?
    /// Fires after a snapshot apply, before pending measurements start. The
    /// C3 gate uses it to capture the first displayed height for the async
    /// Markdown probe.
    var onApplyCompleted: (() -> Void)?
    /// The Code page's `ScrollDownIndicator` visibility. The official view has
    /// no threshold of its own — the host passes `hidden` (part-u §5.1) — and
    /// the host-side predicate is the shared `_canScrollDown` judgement:
    /// `target − visibleBottom > 1 physical pixel` (part-ag §1.3, `0x1019ddbf0`).
    /// The product owns this callback directly: the representable reassigns
    /// its own callback parameters on every update, which would clear one
    /// installed there (TimelineCollectionView.updateUIViewController).
    var onScrollDownIndicatorChanged: ((Bool) -> Void)?
    private var lastScrollDownIndicator: Bool?
    /// One auto-page request per edge episode. Scrolling away re-arms it; a
    /// failed load does not retry on every viewport tick.
    private var latestAutoLoadArmed = true
    /// Set after a local-first latest page keeps `hasNewerItems` for its
    /// background reconcile. Without a latch, a content-height change makes
    /// the viewport dip out of bottom and re-arms the trigger, so the same
    /// read (and its spinner) starts again before the reconcile lands.
    private var latestAutoLoadSuppressed = false
    /// A history page can leave the window shorter than the viewport, which
    /// reads as "at bottom" immediately after the prepend. Do not turn that
    /// into an automatic latest read; require the reader to leave bottom and
    /// come back (or tap the latest prompt) first.
    private var latestAutoLoadNeedsNewBottomVisit = false
    /// The paging/return guards as pure state (testable in `swift test`).
    /// `TimelinePagingPolicy` owns the near-top latch, the opening gate, the
    /// reader-intent generation and the armed bottom return; the controller
    /// only feeds it viewport facts and gestures.
    private var pagingPolicy = TimelinePagingPolicy()
    private var openingBottomDeadline: Task<Void, Never>?
    /// Second, stricter opening latch (b1935 device log 2026-12-03 08:26):
    /// every cold open with older history fired the near-top read at
    /// off=-113 in the same layout pass that applied the first 300-row page,
    /// before the bottom landing ran — the policy gate had already been
    /// released (path not proven from the log; inferred: a release on the
    /// empty placeholder window). The read pulled 3 extra pages (~1,200 rows,
    /// 1-2 s) on every open and queued the reader's status-bar tap behind it
    /// ("scrollToTop queued reason=paging", tap ran 2.1 s later).
    /// This latch only opens on a fact that proves the reader is placed:
    /// a measured landing on content taller than the viewport, a restored
    /// anchor, a drag over real content, a status-bar tap, or the 2 s bound.
    private var openingPlaced = true
    private var openingPlacedDeadline: Task<Void, Never>?
    private var readerIntentGeneration: Int { pagingPolicy.readerIntentGeneration }
    // How close to the top edge starts an automatic older page:
    // `TimelinePagingPolicy.olderPrefetchDistance` (1.5 screens, at least
    // 320 pt), so the page is usually in before the reader reaches the top.
    /// The page's SwiftUI safe area: composer bar + home indicator + keyboard.
    /// The list is a full-bleed representable, so this is its only inset
    /// source. The probe (run 40353074977) measured the proxy inside the
    /// `safeAreaBar` at exactly those three parts, delivered once per change
    /// inside the system animation transaction.
    var safeAreaInsets: UIEdgeInsets = .zero {
        didSet {
            guard oldValue != safeAreaInsets else { return }
            applySafeAreaInsetsIfMounted()
        }
    }

    /// Whether the page inset has been installed once.
    private var hasAppliedInsets = false
    /// The page has finished appearing (fallback for devices whose scroll
    /// view safe area stays zero, e.g. no home indicator).
    private var hasAppeared = false

    /// Applies the page inset only once the scroll view has its own safe area.
    ///
    /// The window alone is not enough: UIKit installs the scroll view's safe
    /// area a pass later, and until then the home-indicator portion cannot be
    /// subtracted — the driver lays the page out 34 pt short and its later
    /// correction glides the visible page by ~113 pt (the "page moves up when
    /// a session opens" report, pp 2026-11-15; b1221 still applied 0→94 then
    /// 94→60 on every open). `applyInsets` is idempotent, so the first
    /// correctly-derivable pass installs the one true value and later passes
    /// are no-ops.
    private func applySafeAreaInsetsIfMounted(wasAtBottom: Bool = false) {
        guard isViewLoaded, view.window != nil else { return }
        guard hasAppliedInsets || collectionView?.safeAreaInsets != .zero || hasAppeared else { return }
        hasAppliedInsets = true
        anchorDriver?.updateSafeAreaInsets(safeAreaInsets, wasAtBottom: wasAtBottom)
    }

    // MARK: - Lifecycle

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .clear
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        // The SwiftUI timeline asked for `.scrollEdgeEffectStyle(.soft, for:
        // .top)`. A bare UICollectionView keeps the system's default (hard)
        // edge effect, which reads as a solid bar over the transparent page;
        // match the old page on both edges.
        collectionView.topEdgeEffect.style = .soft
        // [E] R21 chrome-verify.md — the official Code session neither hides
        // the bottom edge effect nor draws a custom gradient on iOS 26. The
        // system effect is what fades rows passing under the composer's
        // `safeAreaBar`; hiding it removed that fade and left the composer on
        // a flat strip. A bare collection view defaults to the hard style, so
        // ask for the same soft edge the top uses.
        collectionView.bottomEdgeEffect.style = .soft
        collectionView.alwaysBounceVertical = true
        // Keep the system's vertical indicator. The page is full-bleed and the
        // collection owns the whole right edge; hiding it left long timelines
        // with no scroll-position affordance (pp 2026-10-30).
        collectionView.showsVerticalScrollIndicator = true
        collectionView.indicatorStyle = .default
        // [E] CANONICAL/05-layout-scroll.md §5 — the official surface uses
        // `keyboardDismissMode = .interactiveWithAccessory` (raw 4,
        // `0x101a3b344`), not the plain interactive mode.
        collectionView.keyboardDismissMode = .interactiveWithAccessory
        // Kept at the system default, exactly like the official surface (the
        // evidence never finds a write to this property). The official formula
        // subtracts the scroll view's own safe-area insets, so whether UIKit
        // contributes them or not the net inset is the page proxy.
        collectionView.contentInsetAdjustmentBehavior = .automatic
        // The official surface disables UIKit's automatic self-sizing
        // invalidation; the layout owns every height. AA's controlled
        // exceptions are driven explicitly by `applyPreferredHeights` after a
        // reconfigure, so automatic invalidation would only add layout passes.
        collectionView.selfSizingInvalidation = .disabled
        collectionView.delegate = self
        // With a prefetch data source UIKit materializes prepared cells for
        // upcoming rows in the update cycle's idle phase
        // (`_prefetchItemsForPrefetchingContext` → the provider). The row's
        // first SwiftUI layout therefore runs before the frame that scrolls it
        // in. The callback itself has nothing to build: the cells must come
        // from `dequeueReusableCell`, and UIKit's prefetch machinery rejects a
        // cell made by hand (b1029 SIGABRT in
        // `_createPreparedCellForItemAtIndexPath`).
        collectionView.prefetchDataSource = self
        anchorDriver = TimelineAnchorDriver(scrollView: collectionView, inputs: .init(
            contentHeight: { [weak self] in self?.layout.contentHeight ?? 0 },
            rowStart: { [weak self] in self?.layout.attributes(for: $0)?.frame.minY },
            readingAnchor: { [weak self] in self?.anchor(at: $0) },
            // The status-bar tap must land on the first message, not the
            // paging sentinel: the sentinel is an AA-only row (the official
            // header exists only while a page loads), and aligning to its
            // top left a blank band its height tall above the first message
            // (pp 2026-11-26).
            firstRowID: { [weak self] in
                guard let self else { return nil }
                return self.currentItems.first { item in
                    switch item {
                    case .olderPrompt:
                        // While a page loads the sentinel is the official
                        // 36 pt spinner row. Aligning to the first message
                        // then parked the spinner inside the navigation
                        // band (b1923 device 22:47: fly target -77 = -113
                        // + 36, spinner drawn under the title bar). A
                        // loading spinner is the top the reader should see.
                        guard TimelineTopSpinnerPlacement.enabled else { return false }
                        return (self.layout.attributes(for: item.itemID)?.frame.height ?? 0) > 0.5
                    case .latestPrompt, .tail: return false
                    default: return true
                    }
                }?.itemID
            },
            onBottomArrived: { [weak self] in self?.onBottomArrived?() },
            onPlacementChanged: { [weak self] from, to, event in
                guard let self else { return }
                // Reader gestures own their position; this line exists for
                // layout-driven flips (the lost bottom follow after a send).
                guard event.hasPrefix("contentChanged")
                    || event.hasPrefix("safeAreaChanged")
                    || event.hasPrefix("scrolledWithoutAHand") else { return }
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.anchor.placement",
                    sessionID: self.diagnosticSessionID,
                    detail: ["from": from, "to": to, "event": event],
                    dedupe: false)
            },
            onMoverEvent: { [weak self] action, detail in
                guard let self else { return }
                var merged = detail
                merged["action"] = action
                // Arm the overlap probe for exactly one explicit fly; any other
                // motion start or an arrival disarms it again.
                if action == "start" {
                    self.setFlightProbe(merged["spring"] == "fly")
                } else if action == "arrived" || action == "stop" {
                    self.setFlightProbe(false)
                    // The scroll-to-top fly is done (or cut off): the held
                    // near-top shot gets its one re-check, after the arrival
                    // has written its last offset. Judged a turn later: a
                    // new fly replacing a running one reports `stop` first,
                    // and that stop must not release the hold mid-air.
                    if self.pagingPolicy.topFlyActive {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.isViewLoaded,
                                  self.anchorDriver?.state.motion != .flying,
                                  self.pagingPolicy.endTopFly() else { return }
                            self.maybeAutoLoadOlder(self.viewport)
                        }
                    }
                }
                if action == "scroll" {
                    // A coasting tick can fire 50 times a second; keep one
                    // sample per second and name how many it coalesced.
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - self.lastMoverScrollLogAt < 1 {
                        self.coalescedMoverScrolls += 1
                        return
                    }
                    self.lastMoverScrollLogAt = now
                    if self.coalescedMoverScrolls > 0 {
                        merged["coalesced"] = String(self.coalescedMoverScrolls)
                        self.coalescedMoverScrolls = 0
                    }
                }
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.mover",
                    sessionID: self.diagnosticSessionID,
                    detail: merged,
                    dedupe: false)
            },
            settleLayout: { [weak self] in self?.settleLayoutInFrame() }))
        anchorDriver?.setSuspended(navigationSuspended)
        applySafeAreaInsetsIfMounted()
#if AA_TIMELINE_PROBE
        AnchorDeviceProbe.shared.attach { [weak self] in
            guard let self else { return (false, false, "?") }
            return (self.anchorDriver?.state.placement == .end, false,
                    String(describing: self.phase.phase))
        }
#endif
        collectionView.register(TimelineHostingCell.self,
                                forCellWithReuseIdentifier: TimelineHostingCell.reuseIdentifier)
        collectionView.register(AssistantMarkdownCell.self,
                                forCellWithReuseIdentifier: AssistantMarkdownCell.reuseIdentifier)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        layout.host = self
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] collectionView, indexPath, item in
#if AA_TIMELINE_PROBE
            // Hosting-cell creation is the one per-new-row cost a scroll pays
            // inside UICollectionView; time it so a coast hitch can be blamed
            // on cell materialization instead of a background pass.
            let probeCell = CACurrentMediaTime()
            TimelineProbeStore.shared.noteCellProvider()
            TimelineProbeStore.shared.enterSection("cellProvider")
            defer {
                TimelineProbeStore.shared.noteScrollSegment("cellProvider", since: probeCell)
                TimelineProbeStore.shared.leaveSection()
            }
#endif
            if let self, let content = self.content {
                if let streaming = content.assistantStreamingDocument(for: item),
                   self.documentHeights[item.itemID] != nil {
                    let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: AssistantMarkdownCell.reuseIdentifier,
                        for: indexPath) as! AssistantMarkdownCell
                    cell.configure(streaming: streaming,
                                   reveal: content.assistantStreamingReveal(for: item))
                    cell.onStreamingRevealFrame = { [weak self] height in
                        self?.streamingRevealFrame(height, for: item)
                    }
                    cell.onStreamingRevealCaughtUp = { [weak self] in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.content?.streamingRevealDidFinish(for: item)
                            self.reloadFromContent()
                        }
                    }
                    return cell
                }
                if let document = content.assistantMarkdown(for: item),
                   self.documentHeights[item.itemID] != nil {
                    let cell = collectionView.dequeueReusableCell(
                        withReuseIdentifier: AssistantMarkdownCell.reuseIdentifier,
                        for: indexPath) as! AssistantMarkdownCell
                    cell.configure(document,
                                   footer: content.assistantFooter(for: item))
                    // The reveal's per-frame override belongs to the previous
                    // streaming configuration; hand the row back to the
                    // measured height.
                    self.layout.clearStreamingHeight(for: item.itemID)
                    return cell
                }
            }
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TimelineHostingCell.reuseIdentifier,
                                                          for: indexPath) as! TimelineHostingCell
            if let self { self.configureHostedCell(cell, for: item) }
            return cell
        }
    }

    /// The hosted row's one configuration path. Extracted so a stream tick can
    /// re-configure the visible cell in place (a working row's reasoning text)
    /// without a diffable reconfigure; the provider and the fast path must not
    /// drift.
    private func configureHostedCell(_ cell: TimelineHostingCell, for item: TimelineListItem) {
        guard let content else { return }
        // Official 0x101a3ff20: `isMeasured` is item-level and only a
        // width change clears it. A same-width content revision keeps
        // the row measured instead of reopening its one self-measure;
        // the hosting geometry report supplies the new height.
        let isMeasured = layout.heights.isMeasured(
            itemID: item.itemID, width: columnWidth)
        // Seed an unmeasured cell-reported row's one self-measure.
        // Official Part V §2.5: a placeholder row's height is the last
        // measured value (`__height`/`__headerHeight` are
        // `LazyState<CGFloat>`), and 05-layout-scroll.md:93 gives a
        // never-measured row only the estimate tier until the cell
        // materializes. Code has no reveal and re-lays out as data
        // arrives (11-motion-haptics.md:314, 10-chat-page.md:154), so
        // the provider's structural height is the real value when it
        // exists. Without one (streaming or pre-layout content) the row
        // keeps the height `prepare()` already recorded for it — the
        // estimate for a never-shown row, the displayed height
        // otherwise. Letting UIKit fit the pre-layout body instead
        // collapsed a streaming row 44→18 (461 probe); the content's
        // later geometry change supersedes the seed through the
        // changed-only `onContentHeightReport` path.
        let reportsContentHeight = content.usesCellReportedHeight(for: item)
        let seed: CGFloat?
        if !isMeasured, reportsContentHeight {
            if let structural = content.measuredCodeGroupHeight(
                for: item, width: columnWidth) {
                seed = structural
            } else if let displayed = layout.heights.displayedHeight(
                for: item.itemID), displayed > 1 {
                seed = displayed
            } else {
                seed = nil
            }
        } else {
            seed = nil
        }
        // A hosted row's geometry value is its measurement (official
        // `_GeometryActionModifier` → `rowMeasured`,
        // `CANONICAL/05-layout-scroll.md` §2.2). Capture the key and
        // signature this configuration's content belongs to; a
        // width/typography re-key of the same content (rotation does
        // not reconfigure the cell) is still accepted. The Chat rows
        // keep the controller polling path.
        // One slow measure/layout pass of this row (>= 16 ms, shared
        // 250 ms throttle across cells): names the row behind a dropped
        // frame from an exported log.
        cell.onCostReport = { [weak self] source, measure, layoutSeconds, height, width in
            guard let self else { return }
            var detail = ["item": item.itemID,
                          "source": source,
                          "measureMs": String(format: "%.1f", measure * 1000),
                          "layoutMs": String(format: "%.1f", layoutSeconds * 1000),
                          "height": String(format: "%.1f", height),
                          "width": String(format: "%.1f", width)]
            let suppressed = TimelineHostingCell.suppressedCostReports
            if suppressed > 0 { detail["suppressed"] = String(suppressed) }
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.cell.cost",
                sessionID: self.diagnosticSessionID,
                detail: detail,
                dedupe: false)
        }
        if reportsContentHeight {
            let reportKey = content.heightKey(for: item, width: columnWidth)
            let reportSignature = content.contentSignature(for: item)
            cell.onContentHeightReport = { [weak self] height in
                self?.hostedContentHeightReported(
                    height, for: item,
                    reportedKey: reportKey, reportedSignature: reportSignature)
            }
            // The content outgrew the cell's frame (the row is drawing into a
            // height the layout has not taken yet). One line a second from the
            // cell; answers "is the text actually taller than its row" from an
            // exported log (pp 2026-11-28).
            cell.onContentOverflowReport = { [weak self] contentHeight, frameHeight in
                guard let self else { return }
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.row.overflow",
                    sessionID: self.diagnosticSessionID,
                    detail: ["item": item.itemID,
                             "contentH": String(format: "%.1f", contentHeight),
                             "frameH": String(format: "%.1f", frameHeight),
                             "delta": String(format: "%.1f", contentHeight - frameHeight),
                             "isMeasured": isMeasured ? "1" : "0",
                             // The row's text is a deferred summary, so the
                             // 52 pt content here is not the row's real one:
                             // the height will grow again when the content
                             // lands, and no measurement change can stop it.
                             "deferred": content.isContentDeferred(for: item) ? "1" : "0",
                             "estimate": String(format: "%.1f",
                                 content.estimateKind(for: item).height)],
                    dedupe: false)
            }
        } else {
            cell.onContentHeightReport = nil
            cell.onContentOverflowReport = nil
        }
        cell.configure(content.rowView(for: item, width: columnWidth),
                       itemID: item.itemID,
                       policy: content.heightPolicy(for: item),
                       isMeasured: isMeasured,
                       reportsContentHeight: reportsContentHeight,
                       seededHeight: seed)
    }

    override func viewDidLayoutSubviews() {
        let passStarted = CACurrentMediaTime()
        super.viewDidLayoutSubviews()
        // The first mounted pass installs the page inset; before the window
        // there was no scroll-view safe area to subtract (see the helper).
        applySafeAreaInsetsIfMounted()
        if let hosted = measurer as? TimelineHostingHeightMeasurer {
            hosted.updateTraitOverrides(from: traitCollection)
        }
        applyPendingIfNeeded()
        handleContainerHeightChange()
        startAnchorDriverIfNeeded()
        registerTopEdgeScrollView()
        scheduleVisibleCellFrameSync()
        probeFlightOverlapIfNeeded()
        // A layout pass this long inside a tab switch is the page's own
        // reattach cost; `mark` is a no-op outside a switch window.
        let passMs = (CACurrentMediaTime() - passStarted) * 1000
        if passMs >= 8 {
            TabSwitchProbe.shared.mark("layout",
                extra: ["ms": String(format: "%.0f", passMs)])
        }
    }

    /// Lays the collection out now and leaves no visible cell on a frame its
    /// layout no longer holds, before this frame commits.
    ///
    /// An explicit fly's jump and each glide frame realize rows that were
    /// never laid out. Their first height (the cell's one self-measure, a
    /// structural seed, or the hosting geometry report fired from the cell's
    /// own layout) invalidates the layout from inside the pass that realized
    /// them: the measured cell already shows its new height while the rows
    /// under it keep their old frames until the next pass — the next commit.
    /// That commit is the overlap frame (`timeline.row.overlap
    /// source=explicit-return`, upper row grown, lower row unmoved, no other
    /// height change), and the next one is the jump. The periodic
    /// `syncVisibleCellFrames` runs 50 ms later and skips hosted rows, so it
    /// cannot close it. Repeat the pass here until the collection is clean
    /// and every visible cell matches its attributes (bounded).
    private func settleLayoutInFrame() {
        guard isViewLoaded, let collectionView else { return }
        collectionView.layoutIfNeeded()
        guard !navigationSuspended, !isPerformingSnapshot else { return }
        for _ in 0..<Self.inFrameSettlePasses {
            if collectionView.layer.needsLayout() {
                collectionView.layoutIfNeeded()
                continue
            }
            var stale: [IndexPath] = []
            for indexPath in collectionView.indexPathsForVisibleItems {
                guard let cell = collectionView.cellForItem(at: indexPath),
                      let attributes = layout.layoutAttributesForItem(at: indexPath)
                else { continue }
                if abs(cell.frame.minY - attributes.frame.minY) > 0.5
                    || abs(cell.frame.height - attributes.frame.height) > 0.5 {
                    stale.append(indexPath)
                }
            }
            guard !stale.isEmpty else { return }
            let context = UICollectionViewLayoutInvalidationContext()
            context.invalidateItems(at: stale)
            collectionView.collectionViewLayout.invalidateLayout(with: context)
            collectionView.layoutIfNeeded()
        }
    }

    /// Passes `settleLayoutInFrame` may run: a realized row's measurement,
    /// the rows it moved, and one repair of a cell UIKit left behind.
    private static let inFrameSettlePasses = 3

    /// Arms the probe for one fly. The display link matters: a fly changes the
    /// offset on its own timer and does not necessarily run a layout pass, so
    /// a layout-only check would miss the very frames the report describes.
    /// A fly that never reports its arrival disarms after 3 s.
    private func setFlightProbe(_ active: Bool) {
        flightProbeActive = active
        if active {
            flightProbeLogged = false
            flightProbeHeightChanges = 0
            flightProbeArmedAt = CACurrentMediaTime()
            if flightProbeLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(flightProbeTick))
                link.add(to: .main, forMode: .common)
                flightProbeLink = link
            }
        } else {
            flightProbeLink?.invalidate()
            flightProbeLink = nil
        }
    }

    @objc private func flightProbeTick() {
        guard flightProbeActive else { return }
        if CACurrentMediaTime() - flightProbeArmedAt > 3 {
            setFlightProbe(false)
            return
        }
        probeFlightOverlapIfNeeded()
    }

    /// Records the first adjacent-row overlap seen while an explicit
    /// 「回到底部」fly is running (pp 2026-11-16). Uses the presentation frame
    /// when one exists: a row whose height is being animated mid-flight is the
    /// case this probe is looking for, and the model frame alone would hide it.
    private func probeFlightOverlapIfNeeded() {
        guard flightProbeActive, !flightProbeLogged, let collectionView else { return }
        let frames: [(id: String, frame: CGRect)] = collectionView.visibleCells.compactMap { cell in
            guard let cell = cell as? TimelineHostingCell else { return nil }
            let frame = cell.layer.presentation()?.frame ?? cell.frame
            return (cell.itemID ?? "?", frame)
        }.sorted { $0.frame.minY < $1.frame.minY }
        guard frames.count > 1 else { return }
        for index in 0..<(frames.count - 1) {
            let upper = frames[index], lower = frames[index + 1]
            let overlap = upper.frame.maxY - lower.frame.minY
            guard overlap > 0.5 else { continue }
            // The bare tail spacer draws nothing. An animated insert above it
            // places the new row at its final frame while the spacer's cell
            // still slides down from the old one, so the two intersect for the
            // insert's duration without anything visible overlapping (b1968
            // line 3289: a new 46 pt step group over the 12 pt `tail`, both at
            // y=81986). Only a tail that draws its status line can be covered.
            if lower.id == TimelineListItem.tail.itemID,
               lower.frame.height <= TimelineHeightEstimateKind.tail(statusLine: false).height + 0.5 {
                continue
            }
            flightProbeLogged = true
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.row.overlap",
                sessionID: diagnosticSessionID,
                detail: [
                    "source": "explicit-return",
                    "upper": upper.id,
                    "lower": lower.id,
                    "overlap": String(format: "%.1f", overlap),
                    "upperY": String(format: "%.1f", upper.frame.minY),
                    "upperH": String(format: "%.1f", upper.frame.height),
                    "lowerY": String(format: "%.1f", lower.frame.minY),
                    "lowerH": String(format: "%.1f", lower.frame.height),
                    "heightChanges": String(flightProbeHeightChanges),
                    "offsetY": String(format: "%.1f", collectionView.contentOffset.y),
                    "contentH": String(format: "%.1f", collectionView.contentSize.height),
                ],
                dedupe: false)
            return
        }
    }

    /// Which channel last updated one item (`fast` / `snapshot`), written only
    /// when it changes. A row whose content stops matching its model shows up
    /// here first: this is the last path that touched it.
    private func noteUpdatePath(_ itemID: String, path: String, reason: String) {
        if let last = lastUpdatePath, last.itemID == itemID, last.path == path { return }
        lastUpdatePath = (itemID, path)
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.update.path",
            sessionID: diagnosticSessionID,
            detail: ["item": itemID, "path": path, "reason": reason],
            dedupe: false)
    }

    /// One line per backgrounding: how often each update path ran, so a
    /// release build shows whether the fast path silently stopped engaging.
    private func noteUpdateSummary() {
        guard diagFastHits > 0 || diagSnapshotApplies > 0 else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.update.summary",
            sessionID: diagnosticSessionID,
            detail: ["fast": String(diagFastHits),
                     "apply": String(diagSnapshotApplies),
                     "lastFastItem": diagLastFastItem,
                     "lastApplyReason": diagLastSnapshotReason],
            dedupe: false)
    }

    @objc private func appDidEnterBackground() { noteUpdateSummary() }

    // MARK: - timeline.blank

    /// When the current blank band was first seen, or nil while covered.
    private var blankSince: CFTimeInterval?
    /// One line per blank episode; cleared when the band is covered again.
    private var blankLogged = false
    private var blankRecheck: Task<Void, Never>?
    private var lastBlankCheckAt: CFTimeInterval = 0

    /// A visible stretch of transcript with no drawn row under it for at
    /// least `TimelineBlankCoverage.minimumDuration` (b1933: a blank band on
    /// open/refresh no probe caught). A cell counts as drawn only when its
    /// hosting configuration is installed and laid out. A SwiftUI tree that
    /// is installed but has not drawn its first frame is not visible from
    /// here; `undrawn=0` with a hole means missing cells (layout/dequeue),
    /// a hole with `undrawn>0` means cells without content.
    private func noteBlankCoverage(force: Bool = false) {
        guard let collectionView, isViewLoaded, !navigationSuspended else { return }
        let now = CACurrentMediaTime()
        if !force, now - lastBlankCheckAt < 0.1 { return }
        lastBlankCheckAt = now
        let inset = collectionView.adjustedContentInset
        let offsetY = collectionView.contentOffset.y
        let contentH = layout.contentHeight
        let visibleMinY = max(0, offsetY + inset.top)
        let visibleMaxY = min(contentH, offsetY + collectionView.bounds.height - inset.bottom)
        var covered: [(minY: CGFloat, maxY: CGFloat)] = []
        var undrawn = 0
        var visible = 0
        for cell in collectionView.visibleCells where !cell.isHidden && cell.alpha > 0.01 {
            visible += 1
            // `UIHostingConfiguration` replaces the content view with its
            // hosting view, so "drawn" is: a configuration is installed and
            // its view has a laid-out size. A reset cell (configuration nil)
            // is a hole even though the cell frame is on screen.
            let host = cell.contentView
            let drawn = cell.contentConfiguration != nil
                && !host.isHidden && host.alpha > 0.01
                && host.bounds.height >= 1 && host.bounds.width >= 1
            if drawn || cell.frame.height < 8 {
                covered.append((cell.frame.minY, cell.frame.maxY))
            } else {
                undrawn += 1
            }
        }
        let hole = TimelineBlankCoverage.hole(visibleMinY: visibleMinY,
                                              visibleMaxY: visibleMaxY, covered: covered)
        guard hole.largest >= TimelineBlankCoverage.minimumHole else {
            blankSince = nil
            blankLogged = false
            blankRecheck?.cancel()
            blankRecheck = nil
            return
        }
        let since = blankSince ?? now
        blankSince = since
        if now - since >= TimelineBlankCoverage.minimumDuration {
            guard !blankLogged else { return }
            blankLogged = true
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.blank",
                sessionID: diagnosticSessionID,
                detail: [
                    "heldMs": String(Int(((now - since) * 1000).rounded())),
                    "hole": String(Int(hole.largest.rounded())),
                    "total": String(Int(hole.total.rounded())),
                    "holeY": String(Int((hole.largestStart - offsetY).rounded())),
                    "offsetY": String(Int(offsetY.rounded())),
                    "contentH": String(Int(contentH.rounded())),
                    "visibleH": String(Int(collectionView.bounds.height.rounded())),
                    "cells": String(visible),
                    "undrawn": String(undrawn),
                    "items": String(currentItems.count),
                    "paging": historyPaging ? "1" : "0",
                    "scrolling": isScrollMoving ? "1" : "0",
                ],
                dedupe: false)
            // A blank that outlived 200 ms with nothing moving is frozen
            // until the reader scrolls (b1939): repair it now.
            if !isScrollMoving { rematerializeVisibleBand("blank") }
            return
        }
        // Still young: look again once it is old enough to count, even if
        // nothing scrolls or applies in between (a frozen blank is the case
        // that matters most).
        guard blankRecheck == nil else { return }
        blankRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self else { return }
            self.blankRecheck = nil
            self.noteBlankCoverage(force: true)
        }
    }

    /// A visible row that still has no measured or precalc height seconds after
    /// it appeared means the offscreen-measure parking never released it — its
    /// height would stay an estimate. One line per item.
    private func noteEstimateStalls() {
        guard let content, let collectionView, columnWidth > 0 else { return }
        let now = CACurrentMediaTime()
        var live: Set<String> = []
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let item = dataSource.itemIdentifier(for: indexPath) else { continue }
            live.insert(item.itemID)
            let key = content.heightKey(for: item, width: columnWidth)
            if layout.heights.hasMeasuredOrPrecalcHeight(for: key) {
                estimateWatch[item.itemID] = nil
                estimateLogged.remove(item.itemID)
                continue
            }
            let since = estimateWatch[item.itemID] ?? now
            estimateWatch[item.itemID] = since
            guard now - since >= 2, !estimateLogged.contains(item.itemID) else { continue }
            estimateLogged.insert(item.itemID)
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.height.estimate",
                sessionID: diagnosticSessionID,
                detail: ["item": item.itemID,
                         "heldMs": String(Int(((now - since) * 1000).rounded())),
                         "visible": "1"],
                dedupe: false)
        }
        estimateWatch = estimateWatch.filter { live.contains($0.key) }
    }

    /// A finger resting on the list is still `isDragging == true`, but the
    /// reader is not moving anything — parking then would freeze the stream
    /// under a motionless finger. Only a recent offset change counts as the
    /// reader owning the frame.
    private var lastScrollMovementAt: CFTimeInterval = 0

    private var isScrollMoving: Bool {
        guard let collectionView else { return false }
        if collectionView.isDecelerating { return true }
        guard collectionView.isDragging else { return false }
        return CACurrentMediaTime() - lastScrollMovementAt < 0.15
    }

    /// UIKit does not promise `scrollViewDidEndDecelerating` when a
    /// programmatic offset write interrupts the coast (see `requestBottom`),
    /// so a parked snapshot gets a timed re-check instead of relying on that
    /// callback alone.
    /// A reload requested while the list was moving; performed on settle.
    private var reloadDeferred = false

    private var pendingApplyCheck: DispatchWorkItem?

    private func schedulePendingApplyCheck() {
        guard pendingApplyCheck == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingApplyCheck = nil
            guard self.pendingApply != nil || self.reloadDeferred else { return }
            if self.isScrollMoving {
                self.schedulePendingApplyCheck()
            } else {
                self.applyPendingIfNeeded()
            }
        }
        pendingApplyCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func applyPendingIfNeeded() {
        guard !appliesParked, columnWidth > 0 else { return }
        if isScrollMoving { return }
        if reloadDeferred {
            // A deferred reload re-reads the adapter generation, so it also
            // supersedes whatever snapshot was parked before.
            reloadFromContent()
            // Same generation: the parked window (the rest of a first paint)
            // is still the latest content and has to land now.
            if reloadDeferred || pendingApply == nil { return }
        }
        guard let pending = pendingApply else { return }
        pendingApply = nil
        let costStart = CACurrentMediaTime()
        let changed = pending.items.count - Set(currentItems).intersection(pending.items).count
        apply(items: pending.items, animating: pending.animating)
        noteReloadCost(start: costStart, refreshed: costStart, built: costStart,
                       applied: CACurrentMediaTime(), items: pending.items.count,
                       changed: changed, reused: true)
    }

    // MARK: - Top scroll-edge registration (b1926)

    /// The page the collection view registered itself on as the top-edge
    /// content scroll view, and whether a newer page has since taken it.
    private weak var topEdgeRegisteredPage: UIViewController?
    private var topEdgeYielded = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        registerTopEdgeScrollView()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            unregisterTopEdgeScrollView()
        } else {
            registerTopEdgeScrollView()
        }
    }

    /// The navigation bar's soft scroll-edge effect follows the page's
    /// top-edge content scroll view. Left to UIKit's own inference it found
    /// the collection view only on a navigation-bar layout pass after the
    /// timeline mounted — the transcript mounts a frame after the page chrome
    /// (b1923 deferred mount) and the outgoing page is released later — so
    /// the first one or two frames showed the rows sharp under the bar and
    /// then jumped to blurred (pp 2026-12-03). Registering the collection view
    /// from its own first appearance/layout attaches the effect from the
    /// first frame; it then fades in with the content like the rows do.
    /// Newest page wins once; an outgoing page that finds another scroll view
    /// registered yields instead of taking it back on a late layout pass.
    /// Kill switch: `TimelineTopEdgeBlurEarly.enabled`.
    private func registerTopEdgeScrollView(force: Bool = false) {
        guard TimelineTopEdgeBlurEarly.enabled, isViewLoaded, !pageHidden,
              view.window != nil, let collectionView else { return }
        if !force {
            if topEdgeYielded { return }
            if let page = topEdgeRegisteredPage,
               page.contentScrollView(for: .top) === collectionView { return }
        }
        guard let page = topEdgeNavigationPage() else { return }
        let current = page.contentScrollView(for: .top)
        if current === collectionView {
            topEdgeRegisteredPage = page
            topEdgeYielded = false
            return
        }
        if !force, topEdgeRegisteredPage === page, current != nil {
            // Another page took this navigation host over after us.
            topEdgeYielded = true
            return
        }
        topEdgeRegisteredPage = page
        topEdgeYielded = false
        page.setContentScrollView(collectionView, for: .top)
    }

    private func unregisterTopEdgeScrollView() {
        defer {
            topEdgeRegisteredPage = nil
            topEdgeYielded = false
        }
        // Never clear a newer page's registration.
        guard let page = topEdgeRegisteredPage, let collectionView,
              page.contentScrollView(for: .top) === collectionView else { return }
        page.setContentScrollView(nil, for: .top)
    }

    /// The view controller the navigation stack shows for this page: the
    /// ancestor whose parent is the navigation controller, and only while it
    /// is the top of that stack.
    private func topEdgeNavigationPage() -> UIViewController? {
        var ancestor = parent
        while let current = ancestor {
            if let navigation = current.parent as? UINavigationController {
                return navigation.topViewController === current ? current : nil
            }
            ancestor = current.parent
        }
        return nil
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The formula subtracts the scroll view's own safe area. It is zero
        // before the view joins the window and becomes the home indicator
        // afterwards, so the inset must be re-derived here or the page keeps
        // an extra 34 pt below the composer. `applyInsets` is idempotent.
        // The last published viewport is the pre-change one: it tells the
        // driver whether the page was resting on the bottom before a
        // keyboard/composer transition.
        //
        // This callback is also the first one that arrives before the scroll
        // view has its own safe area installed: the gate defers the install to
        // the adjusted-content-inset pass, so the page is never laid out 34 pt
        // short and then corrected under the reader's eyes (pp 2026-11-15;
        // b1224 still applied 0→94 here and 94→60 a few ms later).
        applySafeAreaInsetsIfMounted(wasAtBottom: lastPublishedViewport.measuredAtBottom)
        handleContainerHeightChange()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Bounded fallback: a device whose scroll view safe area stays zero
        // must still get its one page inset.
        hasAppeared = true
        applySafeAreaInsetsIfMounted()
        guard !didMarkActivation else { return }
        didMarkActivation = true
        UserDefaults.standard.set(Date(), forKey: TimelineRenderModeSwitch.lastActiveKey)
        Self.log.notice("aa.timeline.collectionView active")
    }

    func configure(measurer: any TimelineHeightMeasuring, content: TimelineCollectionContentProviding) {
        self.measurer = measurer
        self.content = content
        if isViewLoaded { reloadFromContent() }
    }

    func setMeasurementBudget(milliseconds: Int) {
        measurementPipeline = TimelineMeasurementPipeline(budgetMilliseconds: milliseconds)
    }

    // MARK: - Snapshot

    /// The reload cost waiting for the end of this main-queue turn
    /// (`noteReloadCost`).
    private var pendingReloadCost: (start: CFTimeInterval, applied: CFTimeInterval,
                                    turn: TimelineReloadCostTurn, epoch: Int)?
    /// The split of the `apply` the current `reloadFromContent` ran, for
    /// `timeline.reload.cost` (`a.*`). Cleared before each reload's apply, so
    /// an apply from another path (a parked apply landing) is never
    /// attributed to a reload. Diagnostics only.
    private var lastApplySplit: [String: String]?

    func reloadFromContent(animating: Bool = false) {
        guard let content else { return }
        // Reading `contentGeneration` is what runs the adapter's refresh
        // (grouping, signatures, diff) — 17 ms per flush. While the reader is
        // dragging or coasting that work lands inside the scrolling frame and
        // produced the stream-only hitches (the parked apply left the refresh
        // untouched). Defer the whole reload; `applyPendingIfNeeded` performs
        // it once the list settles.
        if isScrollMoving || (appliesParked && !historyPaging) {
            reloadDeferred = true
            return
        }
        reloadDeferred = false
        // 2026-12-06: split the return-to-chat cost (208–350 ms windows on
        // b2033) into adapter refresh, item build, apply, and the run-loop
        // turn after it (layout + cell materialization + commit).
        let costStart = CACurrentMediaTime()
        let generation = content.contentGeneration
        let refreshed = CACurrentMediaTime()
        guard generation != lastReloadGeneration else {
            noteReloadCost(start: costStart, refreshed: refreshed, built: refreshed,
                           applied: refreshed, items: currentItems.count, changed: 0,
                           reused: true, noOp: true)
            return
        }
        lastReloadGeneration = generation
        let items = (0..<content.itemCount).map { content.item(at: $0) }
        let built = CACurrentMediaTime()
        let changed = items.count - Set(currentItems).intersection(items).count
        lastApplySplit = nil
        apply(items: items, animating: animating)
        let applySplit = lastApplySplit
        lastApplySplit = nil
        noteReloadCost(start: costStart, refreshed: refreshed, built: built,
                       applied: CACurrentMediaTime(), items: items.count, changed: changed,
                       reused: false, applySplit: applySplit)
    }

    /// Logs one reload's split when it cost a frame or more. `turnMs` is the
    /// wait until the main queue runs again: the layout pass, new cells and
    /// the commit that the apply scheduled.
    ///
    /// b2035 review (2026-12-06):
    /// - Every reload logged twice: the same-generation re-read that follows
    ///   an apply in the same main-queue turn measured that same turn again
    ///   (refresh 0.0). Reloads in one turn now coalesce into one line, and a
    ///   same-generation re-read is only reported when its refresh itself
    ///   cost 4 ms or more.
    /// - A turn that spans the app's suspension measured the time in the
    ///   background (667–895 ms entries). A reload that starts in the
    ///   background, or whose turn ends after a background transition, is
    ///   dropped.
    ///
    /// b2036 review (2026-12-06): the coalesced line kept the first reload's
    /// `r.*` split, which on a cached open is the empty pane (`r.rows 0`)
    /// while the 3,000-row build ran in the same turn. The merge now keeps
    /// the split of the reload that refreshed the most rows and names it
    /// (`TimelineReloadCostTurn`: `r.from`, `reloadRows`, `reloadMs`).
    private func noteReloadCost(start: CFTimeInterval, refreshed: CFTimeInterval,
                                built: CFTimeInterval, applied: CFTimeInterval,
                                items: Int, changed: Int, reused: Bool,
                                noOp: Bool = false,
                                applySplit: [String: String]? = nil) {
        let refreshStages = content?.takeRefreshCost()
        guard ClientDiagnosticsLog.shared.isEnabled else { return }
        guard UIApplication.shared.applicationState != .background else { return }
        let refreshMilliseconds = (refreshed - start) * 1000
        if noOp, refreshMilliseconds < 4 { return }
        let ms = Self.costMilliseconds
        var base: [String: String] = [
            "refreshMs": ms(start, refreshed),
            "buildMs": ms(refreshed, built),
            "applyMs": ms(built, applied),
            "items": String(items),
            "changed": String(changed),
            "reused": reused ? "1" : "0",
            "hidden": pageHidden ? "1" : "0",
            "parked": pendingApply == nil ? "0" : "1",
        ]
        if noOp { base["noop"] = "1" }
        let reloadMilliseconds = (applied - start) * 1000
        if var pending = pendingReloadCost {
            // A later reload in the same main-queue turn: one line. The
            // first reload keeps the controller fields; the stage split
            // comes from the reload that refreshed the most rows.
            pending.turn.add(fields: base, stages: refreshStages,
                             milliseconds: reloadMilliseconds, apply: applySplit)
            pending.applied = applied
            pendingReloadCost = pending
            return
        }
        pendingReloadCost = (start: start, applied: applied,
                             turn: TimelineReloadCostTurn(fields: base, stages: refreshStages,
                                                          milliseconds: reloadMilliseconds,
                                                          apply: applySplit),
                             epoch: TimelineAppLifecycleEpoch.current)
        let sessionID = diagnosticSessionID
        DispatchQueue.main.async { [weak self] in
            guard let self, let pending = self.pendingReloadCost else { return }
            self.pendingReloadCost = nil
            guard pending.epoch == TimelineAppLifecycleEpoch.current,
                  UIApplication.shared.applicationState != .background else { return }
            var detail = pending.turn.detail
            let now = CACurrentMediaTime()
            let total = (now - pending.start) * 1000
            guard total >= 16 else { return }
            detail["turnMs"] = ms(pending.applied, now)
            detail["totalMs"] = String(format: "%.1f", total)
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.reload.cost",
                sessionID: sessionID,
                detail: detail,
                dedupe: false)
        }
    }

    /// Records the split of the apply that just ran (see `lastApplySplit`):
    /// `prepMs` entries, signatures and height keys; `measureMs` the
    /// synchronous measurement of `measured` rows; `snapMs` the rest up to
    /// the snapshot hand-off; `diffMs` the synchronous part of
    /// `dataSource.apply` (UIKit's diff and batch update, plus the completion
    /// when UIKit runs it inline); `ms` the whole. `path` is `fast` or
    /// `snapshot.<reason>` (the `timeline.update.path` reason).
    private func noteApplySplit(start: CFTimeInterval, measureStart: CFTimeInterval,
                                measureEnd: CFTimeInterval, measured: Int,
                                snapshotBuilt: CFTimeInterval?, diffApplied: CFTimeInterval?,
                                path: String) {
        guard ClientDiagnosticsLog.shared.isEnabled else { return }
        let ms = Self.costMilliseconds
        let end = diffApplied ?? snapshotBuilt ?? CACurrentMediaTime()
        var split: [String: String] = [
            "ms": ms(start, end),
            "prepMs": ms(start, measureStart),
            "measureMs": ms(measureStart, measureEnd),
            "measured": String(measured),
            "path": path,
        ]
        if let snapshotBuilt {
            split["snapMs"] = ms(measureEnd, snapshotBuilt)
            if let diffApplied { split["diffMs"] = ms(snapshotBuilt, diffApplied) }
        } else {
            split["snapMs"] = ms(measureEnd, end)
        }
        lastApplySplit = split
    }

    private static func costMilliseconds(_ a: CFTimeInterval, _ b: CFTimeInterval) -> String {
        String(format: "%.1f", (b - a) * 1000)
    }

    /// Measures changed/new items before the snapshot applies, then applies.
    /// The layout resolves fixed heights from the cache in `prepare`.
    func apply(items: [TimelineListItem], animating: Bool = false) {
        guard isViewLoaded, let content, columnWidth > 0 else {
            pendingApply = (items: items, animating: animating)
            return
        }
        guard !isPerformingSnapshot else {
            pendingSnapshotUpdate = .apply(items: items, animating: animating)
            return
        }
        // The drawer transition runs its own display link; a snapshot apply
        // plus synchronous measurement inside those frames is what turned a
        // swipe into dropped frames. Park the latest content and apply it the
        // moment the transition ends.
        // Only tail updates park: a history page carries an anchor
        // compensation that has to land on the frame it was computed for (a
        // page parked past the 15 s paging timeout would apply as a plain
        // snapshot and shift the reading position). Item count is not a
        // reliable discriminator — a streamed tail changes the row set too
        // (a new step group appears, the message group splits), and those
        // applies are exactly the ones that dropped frames mid-drag.
        // A hidden page parks its applies; one coalesced generation is enough,
        // because `reloadFromContent` re-reads the adapter's latest content
        // instead of replaying each intermediate flush. The return flushes it
        // (`setPageHidden(false)`), and the 0.1 s check is pointless while
        // hidden, so it is only scheduled for the transition case.
        if appliesParked, !historyPaging {
            pendingApply = (items: items, animating: animating)
            if !pageHidden { schedulePendingApplyCheck() }
            return
        }
        // Same rule for the reader's own gesture: dragging or coasting is the
        // frame the reader is looking at, and a streamed refresh landed inside
        // it every 0.2-1 s (a 16 ms rebuild plus a 19 ms snapshot apply on top
        // of the row being materialized). Park it; `applyPendingIfNeeded`
        // lands the latest content as soon as scrolling settles.
        // Only tail updates park: a snapshot whose item count moved is a
        // prepend/append (history paging), and its anchor correction must
        // land on the frame it was computed for.
        if isScrollMoving, !historyPaging {
            pendingApply = (items: items, animating: animating)
            schedulePendingApplyCheck()
            return
        }
        pendingApply = nil
        // First paint under a moving drawer: build only the bottom of the
        // window now and park the whole window for the settle.
        let landsUnderTransition = navigationSuspended && !hasAppliedSnapshot
        if landsUnderTransition { firstPaintUnderTransition = true }
        var items = items
        if landsUnderTransition, !historyPaging,
           items.count > Self.transitionFirstPaintItems {
            pendingApply = (items: items, animating: false)
            items = Array(items.suffix(Self.transitionFirstPaintItems))
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.firstPaint.transition",
                sessionID: diagnosticSessionID,
                detail: ["items": String(items.count),
                         "parked": String(pendingApply?.items.count ?? 0)],
                dedupe: false)
        }
        hasAppliedSnapshot = true
        isPerformingSnapshot = true
        // Release-build split of this apply for `timeline.reload.cost`
        // (`a.*`): which part of a structural apply costs the frame decides
        // whether a targeted tail update would pay (package 2, 2026-12-06).
        let splitStart = CACurrentMediaTime()
#if AA_TIMELINE_PROBE
        let probeApplyStart = CACurrentMediaTime()
#endif
        let oldItems = currentItems
        let oldIDs = Set(oldItems)
        let offsetAtApplyStart = collectionView.contentOffset.y
        // A window replacement drops the old dynamic rows; a prepend/append
        // keeps them. Compare the first *dynamic* item because `.olderPrompt`
        // / `.latestPrompt` / `.tail` have static identities and both windows
        // can start with `.olderPrompt` (device report 2026-10-23).
        let oldFirstDynamic = oldItems.first(where: Self.isDynamicItem)
        let currentFirstRowID = items.first.flatMap { content.rowIDs(in: $0).first }
        let isHistoryPage: Bool
        if historyPageArriving {
            isHistoryPage = historyPageFirstRowID.map { currentFirstRowID == $0 }
                ?? (currentFirstRowID != nil)
        } else {
            // Outside history paging this is never a history page: the
            // initial-row marker only exists while a page is in flight
            // (`beginHistoryPaging` sets it, `endHistoryPaging` clears it).
            // Without the guard a normal apply compared a real first row
            // against nil, reported "history page", and kept both the
            // snapshot-reuse branch and the stream fast path dark — the
            // 2026-11-25 b1619 report recorded
            // `apply.fastPath.miss.structure` on all 228 applies.
            isHistoryPage = historyPaging
                && currentFirstRowID != nil
                && currentFirstRowID != historyInitialFirstRowID
        }
        let applyingHistoryPage = historyPaging && isHistoryPage
#if AA_TIMELINE_PROBE
        let probeAnchorID = historyAnchorItemID
        let probeOffsetBefore = collectionView.contentOffset.y
        let probeAnchorYBefore = probeAnchorID
            .flatMap { layout.attributes(for: $0) }
            .map { $0.frame.minY - probeOffsetBefore } ?? -1
        TimelineProbeStore.shared.noteHistory(
            "apply-begin hist=\(historyPaging ? 1 : 0) arriving=\(historyPageArriving ? 1 : 0) "
            + "pageFirst=\(historyPageFirstRowID ?? "-") initialFirst=\(historyInitialFirstRowID ?? "-") "
            + "firstRow=\(currentFirstRowID ?? "-") "
            + "oldFirstRow=\(oldItems.first.flatMap { content.rowIDs(in: $0).first } ?? "-") "
            + "oldN=\(oldItems.count) newN=\(items.count) applying=\(applyingHistoryPage ? 1 : 0) "
            + "pending=\(layout.pendingMeasurements.count) "
            + "off=\(probeOffsetBefore) contentH=\(layout.contentHeight) "
            + "anchor=\(probeAnchorID ?? "-") anchorY=\(probeAnchorYBefore)")
#endif
        // The reader owns their current position even if they scrolled while
        // the page was in flight: re-pin the reading anchor to the item under
        // the viewport now. The request-time anchor only covers the wait; the
        // apply must preserve the content the reader is actually looking at
        // across the prepend (device 2026-10-31 13:46: a 37→57 page inserted
        // 49,859 pt above the request anchor and the viewport stayed at the
        // new page's top).
        // b1924 device log 2026-12-03 00:03: the reader never moved, yet this
        // re-pin replaced the begin anchor (into 5.3 / 171.3 / 101.3) with
        // into=-51.7 every time. `anchor(at:)` measures from the title-bar
        // inset (56) while begin and the settle measure from
        // `adjustedContentInset.top` (113), and the row id kept pointing at
        // the begin item, so reanchor paired one item's offset with another
        // item. Each page jumped by exactly begin.into + 51.7 (57/223/153 pt).
        let keepBeginAnchor = TimelineHistoryAnchorKeep.enabled
            && historyAnchorItemID != nil
            && historyBeginOffsetY.map { abs(collectionView.contentOffset.y - $0) <= 1 } == true
        if applyingHistoryPage, keepBeginAnchor {
            probeHistory("apply keep item=\(historyAnchorItemID ?? "-") "
                + "into=\(historyAnchorOffsetIntoRow) off=\(collectionView.contentOffset.y)")
        } else if applyingHistoryPage, let live = anchor(at: collectionView.contentOffset.y),
           let liveItem = currentItems.first(where: { $0.itemID == live.id }) {
            var liveInto = live.offsetIntoRow
            if TimelineHistoryAnchorKeep.enabled {
                // Same reference as begin/settle: the adjusted content inset.
                liveInto += collectionView.adjustedContentInset.top - viewport.topInset
                historyAnchorRowID = content.rowIDs(in: liveItem).first ?? historyAnchorRowID
            }
            historyAnchorItemID = live.id
            historyAnchorOffsetIntoRow = liveInto
            historyBeginOffsetY = collectionView.contentOffset.y
            captureHistoryAnchorSuccessor()
            probeHistory("apply repin item=\(live.id) into=\(liveInto) "
                + "off=\(collectionView.contentOffset.y)")
            if let rowID = content.rowIDs(in: liveItem).first {
                // Keep the request-time order when this row cannot resolve
                // one (a Code group's derived row id can be gone by the time
                // the page applies). Overwriting it with nil left the
                // fallback with nothing durable to re-anchor to.
                if let orderSeq = content.orderSeq(forRowID: rowID) {
                    historyAnchorRowID = rowID
                    historyAnchorOrderSeq = orderSeq
                }
            }
            anchorDriver?.beginHistoryPaging(anchorID: live.id,
                                             offsetIntoRow: liveInto)
        }
        let windowReplaced = !items.isEmpty
            && (oldFirstDynamic.map { !items.contains($0) } ?? true)
        // Parked heights belong to the window that is leaving; their rows and
        // the parked offset must not land on the replacement's snapshot.
        if windowReplaced { layout.discardParkedHeights() }
        let resolveWindowBottom = windowReplaced && windowReplacementReturn
            && insertionProjection == nil
#if AA_TIMELINE_PROBE
        let probeEntriesStart = CACurrentMediaTime()
        TimelineProbeStore.shared.noteStage(
            "apply.prep", seconds: probeEntriesStart - probeApplyStart)
#endif
        let entries: [TimelineContentEntry] = items.map { item in
            TimelineContentEntry(item: item, signature: content.contentSignature(for: item))
        }
        let change = signatures.update(entries)
        let changed = Set(change.changed)
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "apply.entries", seconds: CACurrentMediaTime() - probeEntriesStart)
#endif
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteApply(items: items, changedCount: change.changed.count,
                                            animating: animating,
                                            contentHeight: layout.contentHeight,
                                            pendingMeasurements: layout.pendingMeasurements.count)
#endif
        // A diffable reconfigure can let UIKit apply the new preferred height
        // before our animation starts; remember where the row was so the
        // animation can start there instead of from the already-final frame.
        //
        // Only rows whose content just changed may animate. Recording every
        // interactive row made a first measurement (estimate → measured while
        // scrolling) animate too, which visibly changed the tool/body gaps
        // under the reader's finger (device report 2026-10-22/23). A row with
        // no recorded height applies its new height directly.
        var beforeHeights: [String: CGFloat] = [:]
        for item in items where changed.contains(item)
            && content.heightPolicy(for: item) == .interactive {
            if let height = layout.attributes(for: item.itemID)?.frame.height {
                beforeHeights[item.itemID] = height
            }
        }
        let recordedAt = CACurrentMediaTime()
        previousInteractiveHeights = beforeHeights.mapValues {
            PreChangeHeight(height: $0, recordedAt: recordedAt)
        }
        // A content change and a key change are not the same set: rotation,
        // Dynamic Type and a typography setting produce a new width/key with
        // an unchanged signature. Measure anything the cache has no real
        // height for, and reconfigure every cell whose key moved: the cell's
        // SwiftUI text reads the type scale from UserDefaults, which is not
        // observable, so a new height without a reconfigure would pair the
        // new frame with the old font.
        var toMeasure: [TimelineListItem] = []
        var reconfigure = changed
        // Same offscreen rule as the async settle pass: a row far above the
        // reader keeps its estimate until it can be seen. Without this, the
        // next ordinary apply (a stream tick) synchronously measures every
        // unmeasured row of the history page it just prepended.
        //
        // A first layout has no attributes, so the rule has no position to
        // compare. Measuring every attribute-less row there would pay the
        // whole history's text layout before the first frame (588 items,
        // ~0.8 s on the 2026-11-24 device log); measure only the tail the
        // opening lands on and leave the rest to the pending pass.
        let measurementTop = viewport.offsetY + viewport.topInset
        let measurementSkipAbove = measurementTop
            - max(Self.pendingMeasurementPrefetchMargin, viewport.visibleHeight * 1.5)
        // A first layout or a window replacement leaves most rows without
        // attributes; a mid-list insertion or a stream tick leaves only a
        // few. Tail-only measurement is for the former. The latter keeps the
        // old "measure anything without a height" rule: a row inserted above
        // the viewport still needs its real height before the reader scrolls
        // to it (the autorun seed fixture asserts exactly that).
        var attributeLessCount = 0
        for item in items where layout.attributes(for: item.itemID) == nil {
            attributeLessCount += 1
        }
        let openingLayout = attributeLessCount > max(48, items.count / 2)
        let measurementTailLimit = openingLayout
            ? TimelineSynchronousMeasurementSelection.openingTailLimit
            : items.count
#if AA_TIMELINE_PROBE
        let probeHeightKeyStart = CACurrentMediaTime()
#endif
        for (index, item) in items.enumerated() {
            let key = content.heightKey(for: item, width: columnWidth)
            if layout.heights.currentKey(for: item.itemID) != key {
                // Install the key before the snapshot applies. A hosted cell
                // can report its new content height during the update, and
                // that report must land on the key this apply established,
                // not on the revision it replaced.
                layout.heights.setCurrentKey(key)
                // A new revision gets its own first-layout window before the
                // one-shot fallback fit; the cell was just reconfigured.
                hostedFallbackFirstSeenAt[item.itemID] = nil
                reconfigure.insert(item)
            }
            let needsMeasurement = changed.contains(item)
                || !layout.heights.hasMeasuredOrPrecalcHeight(for: key)
            if TimelineSynchronousMeasurementSelection.shouldMeasure(
                index: index,
                itemCount: items.count,
                needsMeasurement: needsMeasurement,
                attributesMaxY: layout.attributes(for: item.itemID)?.frame.maxY,
                skipAbove: measurementSkipAbove,
                tailLimit: measurementTailLimit) {
                toMeasure.append(item)
            }
        }
        // A history merge or window replacement can leave 100+ rows without a
        // real height. Measuring them all before the snapshot cost 196 ms in
        // one pass (probe 2026-11-25, n=145). Only the rows near the viewport
        // belong in this pass; the rest stay pending and the offscreen pass
        // measures them as they approach. Rows without attributes keep their
        // opening rule (the tail is already bounded there).
        if !applyingHistoryPage,
           toMeasure.count > TimelineSynchronousMeasurementSelection.batchLimit {
            let prefetch = max(Self.pendingMeasurementPrefetchMargin,
                               viewport.visibleHeight * 1.5)
            let top = measurementTop - prefetch
            let bottom = measurementTop + viewport.visibleHeight + prefetch
            toMeasure = toMeasure.filter { item in
                // A changed row is a new or edited row, not leftover window
                // backlog: a mid-list insertion must take its real height even
                // outside the viewport (the autorun gesture fixture asserts
                // exactly that). Only the merely-unmeasured backlog is
                // trimmed to the viewport band.
                if changed.contains(item) { return true }
                guard let attributes = layout.attributes(for: item.itemID) else { return true }
                return TimelineSynchronousMeasurementSelection.isNearViewport(
                    minY: attributes.frame.minY, maxY: attributes.frame.maxY,
                    top: top, bottom: bottom)
            }
        }
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "apply.heightKey", seconds: CACurrentMediaTime() - probeHeightKeyStart)
        let probeMeasureStart = CACurrentMediaTime()
#endif
        let splitMeasureStart = CACurrentMediaTime()
        if !applyingHistoryPage {
            // The history page's new rows are offscreen above the reading
            // anchor; let the layout's estimates place them and let cells
            // measure when they become visible (official arriving/guessed).
            // Other applies while the request is in flight still measure.
            measureSynchronously(toMeasure, width: columnWidth)
        }
        let splitMeasureEnd = CACurrentMediaTime()
        let splitMeasured = applyingHistoryPage ? 0 : toMeasure.count
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "apply.measure", seconds: CACurrentMediaTime() - probeMeasureStart)
        TimelineProbeStore.shared.noteMeasureDuration(CACurrentMediaTime() - probeApplyStart)
        let probePostMeasureStart = CACurrentMediaTime()
        TimelineProbeStore.shared.noteHistory(
            "apply-measure skipped=\(applyingHistoryPage ? 1 : 0) n=\(toMeasure.count) "
            + "ms=\(Int(((CACurrentMediaTime() - probeMeasureStart) * 1000).rounded()))")
#endif
        // Recompute the prepend target from the heights this apply will use.
        if let projection = insertionProjection,
           let projected = projectedHistoryLayout(items: items,
                                                  anchorRowID: projection.anchorRowID,
                                                  edge: projection.edge) {
            layout.updateInsertionOwed(layout: projected)
        }
        let liveIDs = Set(items.map(\.itemID))
        documentHeights = documentHeights.filter { liveIDs.contains($0.key) }
        hostedGeometryKeys = hostedGeometryKeys.filter { liveIDs.contains($0.key) }
        hostedFallbackFitWidths = hostedFallbackFitWidths.filter { liveIDs.contains($0.key) }
        hostedFallbackFirstSeenAt = hostedFallbackFirstSeenAt.filter { liveIDs.contains($0.key) }
        pendingHostedReports = pendingHostedReports.filter { liveIDs.contains($0.key) }

        // A window replacement can shrink the content (a history window
        // replaced by the latest page). The old offset then points past the
        // new content while the diffable apply commits, every visible row is
        // gone, and UIKit only clamps on the next layout — the blank page of
        // the 2026-10-31 08:31 report (`off=74077` while the new
        // `contentH=46157`, visible rows 0). The armed bottom return makes the
        // target known before the swap, so place the offset inside the
        // replacement's range now; the completion resolves the exact bottom.
        if resolveWindowBottom {
            let newBottom = TimelineOffsetTarget.bottomOffset(
                contentHeight: projectedContentHeight(items: items),
                containerHeight: collectionView.bounds.height,
                topInset: collectionView.adjustedContentInset.top,
                bottomInset: collectionView.adjustedContentInset.bottom)
            if collectionView.contentOffset.y > newBottom {
                collectionView.setContentOffset(
                    CGPoint(x: collectionView.contentOffset.x, y: newBottom), animated: false)
            }
        }

#if AA_TIMELINE_PROBE
        let probeSnapshotStart = CACurrentMediaTime()
        TimelineProbeStore.shared.noteStage(
            "apply.postMeasure", seconds: probeSnapshotStart - probePostMeasureStart)
#endif
        // A stream tick changes one row's content but not the item list. The
        // committed snapshot already holds exactly these identifiers, so ask
        // it for those items and reconfigure the changed rows instead of
        // rebuilding a ~590-item snapshot and letting the data source diff it
        // again (the 2026-11-08 probe measured 19 ms for one such apply).
        // Any structural change — a prepend, a window replacement, a prompt
        // or tail identity move — keeps the full rebuild below.
        let existingChanges = items.filter { oldIDs.contains($0) && reconfigure.contains($0) }
        let structureUnchanged = !windowReplaced
            && !isHistoryPage
            && !applyingHistoryPage
            && oldItems.count == items.count
            && oldItems == items
        // A stream tick that only rewrites the reply already on screen does
        // not need the diffable machinery. `reconfigureItems` + `apply` costs
        // a snapshot rebuild plus UIKit's commit wait (~5 ms + ~11 ms on the
        // 2026-11-25 b1607 device probe), while the row's own content lives
        // in one visible cell and the layout can patch its height directly.
        // Everything else — a new row, a tail or prompt move, a hidden cell,
        // an animated arrival — keeps the snapshot path below.
        // An explicit 「回到底部」 fly animates the height corrections frame by
        // frame; a cell grown in place would paint past a layout that has not
        // caught up yet (the `timeline.row.overlap` probe exists for exactly
        // that window, pp 2026-11-16). Keep the snapshot path while the fly
        // runs.
        if structureUnchanged, !animating, !flightProbeActive,
           changed.count == 1,
           reconfigure.count == 1, existingChanges.count == 1,
           let streamedItem = changed.first {
            let indexPath = dataSource.indexPath(for: streamedItem)
            let visibleCell = indexPath.flatMap { collectionView.cellForItem(at: $0) }
            // A working row's reasoning text is a hosted SwiftUI row. Run the
            // provider's own configure on the cell already on screen; its
            // geometry report owns the height exactly as after a reconfigure,
            // and the item's structure did not move.
            //
            // The tail is excluded: its height comes from the queued-bubble
            // rule the apply writes as a precalc, and re-configuring it alone
            // settles at the spacer height (autorun `tail flap: settled at
            // 12.0, expected 32`). The chat reply cell is excluded too — its
            // reveal runs a per-frame clamp and the apply's measured height is
            // not the displayed height (`textkit M4: stored 313.0 vs reveal
            // clamp 174.0`).
            let policy = content.heightPolicy(for: streamedItem)
            let beforeHeight = layout.attributes(for: streamedItem.itemID)?.frame.height
            if let hosting = visibleCell as? TimelineHostingCell, policy != .tail,
               policy != .interactive || beforeHeight != nil {
                configureHostedCell(hosting, for: streamedItem)
                if policy == .interactive, let beforeHeight {
                    // An interactive row's height is a fitting pass the
                    // reconfigure path polls after the apply; run the same poll
                    // here, or the row keeps its old frame (`content update:
                    // row is 405.0pt after the detail cleared`).
                    previousInteractiveHeights[streamedItem.itemID] = PreChangeHeight(
                        height: beforeHeight, recordedAt: CACurrentMediaTime())
                    applyPreferredHeights(for: [streamedItem],
                                          beforeHeights: [streamedItem.itemID: beforeHeight])
                }
                currentItems = items
                isPerformingSnapshot = false
                noteApplySplit(start: splitStart, measureStart: splitMeasureStart,
                               measureEnd: splitMeasureEnd, measured: splitMeasured,
                               snapshotBuilt: nil, diffApplied: nil, path: "fast")
                diagFastHits += 1
                diagLastFastItem = streamedItem.itemID
                noteUpdatePath(streamedItem.itemID, path: "fast", reason: "ok")
                noteEstimateStalls()
                noteBlankCoverage(force: true)
                onApplyCompleted?()
                schedulePendingMeasurements()
#if AA_TIMELINE_PROBE
                TimelineProbeStore.shared.noteStage(
                    "apply.fastPath.hit.hosted",
                    seconds: CACurrentMediaTime() - probeApplyStart)
#endif
                return
            }
        }
        // Why the tick kept the snapshot path. One stage per apply in the probe
        // build; the same reason rides `timeline.update.path` in release.
        let missReason: String
        if !structureUnchanged {
            missReason = "structure"
        } else if animating {
            missReason = "animating"
        } else if flightProbeActive {
            missReason = "flight"
        } else if changed.count != 1 {
            missReason = "count"
        } else if reconfigure.count != 1 {
            missReason = "reconfig"
        } else if existingChanges.count != 1 {
            missReason = "existing"
        } else {
            // The single changed item has no visible cell the fast path can
            // drive (offscreen, or a cell type it does not own).
            missReason = "cell"
        }
        diagSnapshotApplies += 1
        diagLastSnapshotReason = missReason
        noteUpdatePath(changed.count == 1 ? (changed.first?.itemID ?? "-") : "multi",
                       path: "snapshot", reason: missReason)
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "apply.fastPath.miss.\(missReason)", seconds: 0)
#endif
        var snapshot: NSDiffableDataSourceSnapshot<TimelineCollectionSection, TimelineListItem>
        if structureUnchanged {
            let committed = dataSource.snapshot()
            if committed.itemIdentifiers == items {
                snapshot = committed
                if !existingChanges.isEmpty { snapshot.reconfigureItems(existingChanges) }
            } else {
                snapshot = NSDiffableDataSourceSnapshot<TimelineCollectionSection, TimelineListItem>()
                snapshot.appendSections([.main])
                snapshot.appendItems(items)
                if !existingChanges.isEmpty { snapshot.reconfigureItems(existingChanges) }
            }
        } else {
            snapshot = NSDiffableDataSourceSnapshot<TimelineCollectionSection, TimelineListItem>()
            snapshot.appendSections([.main])
            snapshot.appendItems(items)
            if !existingChanges.isEmpty { snapshot.reconfigureItems(existingChanges) }
        }
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "apply.snapshotBuild", seconds: CACurrentMediaTime() - probeSnapshotStart)
#endif
        // The height a row displayed under the content this apply replaces. A
        // cell fit equal to it is the previous content, not the new height:
        // the hosting body updates on a later layout pass.
        var staleFits: [String: CGFloat] = [:]
        for item in existingChanges where changed.contains(item) {
            if let height = beforeHeights[item.itemID] { staleFits[item.itemID] = height }
        }
#if AA_TIMELINE_PROBE
        var probeApplyReturnedAt: CFTimeInterval = 0
#endif
        currentItems = items
        layoutStructureRevision &+= 1
        let splitSnapshotBuilt = CACurrentMediaTime()
        defer {
            noteApplySplit(start: splitStart, measureStart: splitMeasureStart,
                           measureEnd: splitMeasureEnd, measured: splitMeasured,
                           snapshotBuilt: splitSnapshotBuilt,
                           diffApplied: CACurrentMediaTime(),
                           path: "snapshot." + missReason)
        }
        dataSource.apply(snapshot, animatingDifferences: animating) { [weak self] in
            guard let self else { return }
#if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteApplyDuration(CACurrentMediaTime() - probeApplyStart)
            // The completion can run after UIKit commits and lays the snapshot
            // out; this separates that wait from the synchronous apply.
            if probeApplyReturnedAt > 0 {
                TimelineProbeStore.shared.noteStage(
                    "apply.commitWait",
                    seconds: CACurrentMediaTime() - probeApplyReturnedAt)
            }
#endif
            self.isPerformingSnapshot = false
#if AA_TIMELINE_PROBE
            let probeOffsetAfter = self.collectionView.contentOffset.y
            let probeAnchorYAfter = probeAnchorID
                .flatMap { self.layout.attributes(for: $0) }
                .map { $0.frame.minY - probeOffsetAfter } ?? -1
            TimelineProbeStore.shared.noteHistory(
                "apply-end applying=\(applyingHistoryPage ? 1 : 0) "
                + "off=\(probeOffsetBefore)->\(probeOffsetAfter) "
                + "d=\(probeOffsetAfter - probeOffsetBefore) "
                + "anchor=\(probeAnchorID ?? "-") anchorY=\(probeAnchorYBefore)->\(probeAnchorYAfter) "
                + "contentH=\(self.layout.contentHeight)")
#endif
            if resolveWindowBottom { self.resolveWindowReplacementBottom() }
            if landsUnderTransition {
                // The suspended driver places nothing; land this first paint
                // at the bottom so the slide reveals the latest messages.
                self.collectionView.layoutIfNeeded()
                self.anchorDriver?.placeEndImmediately()
            }
            self.onApplyCompleted?()
            self.schedulePendingMeasurements()
            self.noteEstimateStalls()
            self.noteBlankCoverage(force: true)
            // A reconfigured interactive row (fold, notice) changes height in
            // SwiftUI after the apply; the single visible-cell pass can see
            // the old content, stop early, and leave the row at its previous
            // height — the blank band under a collapsed tool. Poll the
            // reconfigured rows like the explicit reconfigure path does, on
            // the same one-turn deferral: the hosted body updates on the next
            // layout pass, and reading it inside this completion measures the
            // content the apply replaced.
            if let content = self.content {
                let interactive = existingChanges.filter {
                    content.heightPolicy(for: $0).acceptsPreferredHeight
                }
                if !interactive.isEmpty {
                    DispatchQueue.main.async { [weak self] in
                        // The local copy is this apply's truth; a queued next
                        // apply may have replaced the shared dictionary.
                        self?.applyPreferredHeights(for: interactive,
                                                    staleFits: staleFits,
                                                    beforeHeights: beforeHeights)
                    }
                }
            }
            self.scheduleVisibleCellSettle()
            self.scheduleVisibleCellFrameSync()
            if applyingHistoryPage {
                // Commit the page's layout before resolving the row: the old
                // anchor item has already left the window, and the new item's
                // frame only exists after this pass.
                self.collectionView.layoutIfNeeded()
                self.reanchorHistoryPageIfNeeded()
                self.anchorDriver?.enforceReadingPlacement()
                // The first pass can still park a correction; resolve once
                // more against the settled frames.
                self.collectionView.layoutIfNeeded()
                self.anchorDriver?.enforceReadingPlacement()
                self.endHistoryPaging()
                self.beginHistoryAnchorSettling()
                // The placement above moved the offset inside this update;
                // UIKit materialized cells for the update's rect, not the
                // reader's. Lay the final band out now.
                self.rematerializeVisibleBand("historyPlace")
            }
            self.publishViewport()
            if self.layout.insertionOwedIsSettled {
                self.insertionProjection = nil
            }
            // A structural snapshot (window replacement, prompt/trim count
            // change) can move visible cells across index paths. Reconcile
            // them in this update, before the next frame: the deferred
            // 50 ms pass skips hosted rows and cannot repair a cell that
            // renders the previous item's content in the wrong frame.
            //
            // Never do it while the page follows `.end`: the keyboard and
            // composer inset animations own the offset there, and a
            // reconfigure/layout inside that transaction drops the follow
            // (pp device report 2026-10-31 06:26: the page stayed mid-air
            // after the keyboard collapsed). A reading page has no such
            // inset-driven offset to preserve.
            if (windowReplaced || items.count != oldItems.count),
               self.anchorDriver?.state.placement != .end {
                self.collectionView.layoutIfNeeded()
                self.syncVisibleCellFrames(forceHosted: true, layoutNow: true)
                // A prepend/window fill compensates the offset inside this
                // update, but UIKit materializes cells for the update's own
                // visible rect: the band the reader ends up looking at can
                // still hold the previous coordinates' cells — a blank
                // viewport until the next scroll (pp 2026-11-26: load-older
                // plus a fill added 11 rows above, the offset jumped +9,661
                // with the anchor held at −87, and the screen stayed blank).
                // Repeat the forced rebind once, after the update cycle has
                // committed the new offset and cell frames.
                if items.count != oldItems.count
                    || abs(self.collectionView.contentOffset.y - offsetAtApplyStart) > 200 {
                    let controller = self
                    DispatchQueue.main.async {
                        guard controller.isViewLoaded,
                              !controller.navigationSuspended else { return }
                        // `layoutIfNeeded` alone was a no-op here: the offset
                        // moved inside UIKit's update, whose own layout pass
                        // consumed the dirty flag against the update's rect,
                        // so nothing was pending and the band stayed without
                        // cells until the reader scrolled (b1939 2026-12-03).
                        controller.rematerializeVisibleBand("applyAsync")
                    }
                }
            }
            self.performPendingSnapshotUpdate()
        }
#if AA_TIMELINE_PROBE
        // Only the synchronous part of `dataSource.apply` is measured here;
        // the completion above runs after UIKit commits the snapshot.
        probeApplyReturnedAt = CACurrentMediaTime()
        TimelineProbeStore.shared.noteStage(
            "apply.snapshot", seconds: probeApplyReturnedAt - probeSnapshotStart)
#endif
    }

    /// Run the newest snapshot request once the in-flight one has finished.
    private func performPendingSnapshotUpdate() {
        guard let pending = pendingSnapshotUpdate else { return }
        pendingSnapshotUpdate = nil
        switch pending {
        case .apply(let items, let animating):
            apply(items: items, animating: animating)
        case .reconfigure(let items):
            reconfigure(items)
        }
    }

    /// Re-renders existing cells without touching signatures or measurement.
    /// This is the C3 gate's fold/tail path: the cell's preferred height is
    /// the correction signal, exactly as a disclosure toggle behaves.
    func reconfigure(_ items: [TimelineListItem]) {
        guard dataSource != nil else { return }
        guard !isPerformingSnapshot else {
            pendingSnapshotUpdate = .reconfigure(items: items)
            return
        }
        var snapshot = dataSource.snapshot()
        let present = items.filter { snapshot.itemIdentifiers.contains($0) }
        guard !present.isEmpty else { return }
        // Explicit reconfigure (a fold toggle, a notice card) changes the
        // hosted content without a signature change. Record the visible
        // heights so only these rows animate from where the reader saw them;
        // every other row's fit applies directly.
        var beforeHeights: [String: CGFloat] = [:]
        if let content {
            for item in present where content.heightPolicy(for: item) == .interactive {
                if let height = layout.attributes(for: item.itemID)?.frame.height {
                    beforeHeights[item.itemID] = height
                }
            }
        }
        let recordedAt = CACurrentMediaTime()
        previousInteractiveHeights = beforeHeights.mapValues {
            PreChangeHeight(height: $0, recordedAt: recordedAt)
        }
        // A reconfigure changes content (fold state, notice card), and the
        // content revision is part of the height key. Install the new key
        // before the snapshot applies: the settled fit this path reports
        // through `applyPreferredHeight` must land on the key the layout
        // carries, or the `staleKey` gate drops the row's only correction.
        if let content {
            for item in present {
                let key = content.heightKey(for: item, width: columnWidth)
                if layout.heights.currentKey(for: item.itemID) != key {
                    layout.heights.setCurrentKey(key)
                }
            }
        }
        isPerformingSnapshot = true
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.isPerformingSnapshot = false
            // The controlled-exception rows keep the legacy path and have no
            // heightDidChange channel; ask the visible rows for their fitting
            // height after the new content has laid out.
            DispatchQueue.main.async { [weak self] in
                self?.applyPreferredHeights(for: present, beforeHeights: beforeHeights)
            }
            self.performPendingSnapshotUpdate()
        }
    }

    /// An item whose identity changes when the timeline window is replaced.
    /// The prompts and the tail are fixed cases and survive every window.
    private static func isDynamicItem(_ item: TimelineListItem) -> Bool {
        switch item {
        case .group, .notice, .pending: return true
        case .olderPrompt, .latestPrompt, .workingStatus, .tail: return false
        }
    }

    /// The reveal's per-frame clamped height. `nil` means the reveal ended and
    /// the row returns to its measured height.
    private func streamingRevealFrame(_ height: CGFloat?, for item: TimelineListItem) {
        // A not-yet-laid-out block can report its origin; never collapse a row.
        if let height, height < 8 { return }
        let state = layoutInteractionState()
        // While the reader is pinned to the bottom the follower owns the
        // offset; the layout only invalidates the item height.
        // A programmatic return (pill/send/keyboard) owns the offset until
        // its animation ends; the reveal follower must not cancel it.
        let animating = phase.phase == .animating
        let following = height != nil
            && (anchorDriver?.state.placement == .end) && !animating
        if let height {
#if DEBUG
            debugStreamingFrameCalls += 1
            if following { debugStreamingFollowEligibleFrames += 1 }
#endif
            layout.applyStreamingHeight(height, for: item.itemID,
                                        adjustOffset: !(following || animating))
        } else {
            layout.clearStreamingHeight(for: item.itemID)
        }
    }

    private func resolveWindowReplacementBottom() {
        guard collectionView != nil, !navigationSuspended else { return }
        // A gesture that began after the request always wins, and so does any
        // reader-driven move — including the status-bar scroll-to-top, which
        // is neither tracking nor decelerating. The policy voids the armed
        // return when the reader moved since it was armed.
        guard windowReplacementReturn,
              !phase.userIsScrolling,
              collectionView?.isTracking != true,
              collectionView?.isDecelerating != true else {
            windowReplacementReturn = false
            pagingPolicy.disarmBottomReturn()
            return
        }
        guard pagingPolicy.resolveBottomReturn() else {
            windowReplacementReturn = false
            return
        }
        windowReplacementReturn = false
        anchorDriver?.windowReplaced(readerTookOver: false)
    }

    private func replayPendingGestureBottomRequest() {
        guard let request = pendingGestureBottomRequest else { return }
        guard !phase.userIsScrolling,
              !collectionView.isTracking,
              !collectionView.isDecelerating else { return }
        pendingGestureBottomRequest = nil
        // The deferred request must not fire after the reader moved on their
        // own (e.g. dragged up to the top while the request was queued).
        guard request.generation == pagingPolicy.readerIntentGeneration else { return }
        // Keep the original caller in the log: replaying without it tagged a
        // reader's own parked pill tap as `other`, and the schema's "a forced
        // request with no pill tap beside it is the app's doing" rule then
        // read it as a programmatic pull.
        requestBottom(animated: request.animated, forced: request.forced,
                      source: request.source + "/gesture-replay")
    }

    private func applyPreferredHeights(for items: [TimelineListItem],
                                       staleFits: [String: CGFloat] = [:],
                                       beforeHeights: [String: CGFloat] = [:]) {
        settlePreferredHeights(for: items, attempt: 0, staleFits: staleFits,
                               beforeHeights: beforeHeights)
    }

    /// The hosting content of a reconfigured exception row updates on a later
    /// layout pass. The first gate run read the old collapsed fitting height
    /// (248.7) while the content had already expanded (404.3); a single
    /// immediate read is racy. Poll the cell's content fitting for a few
    /// frames and apply when it changes. This is the legacy path for the
    /// exception rows, which have no `heightDidChange` channel.
    private(set) var preferredDiagnostics: [String: Int] = [:]
#if DEBUG
    /// The last few fitting requests of the legacy exception path, for the gate.
    private(set) var debugPreferredFitProbe: [String] = []
#endif

    private func notePreferred(_ key: String) {
        preferredDiagnostics[key, default: 0] += 1
    }

    private static let rowHeightAnimationDuration: TimeInterval = 0.18
    /// How long a pre-change height may still start an animation. The apply's
    /// own settle window is under 0.5 s; a record older than this is a stale
    /// measurement, not a content change the reader is watching.
    private static let preChangeRecordLifetime: TimeInterval = 1.0

    /// One host-driven row-height animation. A custom layout cannot rely on
    /// `UIView.animate` to move cell frames, so a display link walks the
    /// height from the current frame to the measured target and the layout's
    /// display override repositions the cells each frame.
    private struct RowHeightAnimation {
        let item: TimelineListItem
        let key: TimelineHeightKey
        let from: CGFloat
        let to: CGFloat
        let start: TimeInterval
        let duration: TimeInterval
    }
    private var rowHeightAnimations: [ObjectIdentifier: (RowHeightAnimation, CADisplayLink)] = [:]
    #if DEBUG
    private(set) var debugRowHeightAnimationsStarted = 0
    var debugActiveRowHeightAnimations: Int { rowHeightAnimations.count }
    #endif
    /// A pre-change height recorded by the apply that is about to change a
    /// row's content. The timestamp bounds its lifetime: a scroll-driven
    /// first measurement a second later must not animate from it.
    private struct PreChangeHeight {
        let height: CGFloat
        let recordedAt: TimeInterval
    }

    /// Displayed heights of the rows whose content changed in the latest
    /// apply, so a fold animation starts where the reader saw the row. The
    /// apply-completion settle gets its own copy passed in: a queued next
    /// apply must not overwrite the records its predecessor still needs.
    private var previousInteractiveHeights: [String: PreChangeHeight] = [:]

    private func animateRowHeight(to target: CGFloat, for item: TimelineListItem,
                                  key: TimelineHeightKey, from: CGFloat) {
        stopRowHeightAnimation(for: item.itemID)
        guard abs(target - from) >= 1 else {
            layout.applyMeasuredHeight(target, for: item.itemID, key: key)
            layout.clearStreamingHeight(for: item.itemID)
            return
        }
        // Pin the display to the old height first; the layout may already
        // carry the fitted one.
        layout.applyStreamingHeight(from, for: item.itemID)
        let animation = RowHeightAnimation(item: item, key: key, from: from,
                                           to: target,
                                           start: CACurrentMediaTime(),
                                           duration: Self.rowHeightAnimationDuration)
        #if DEBUG
        debugRowHeightAnimationsStarted += 1
        #endif
        let link = CADisplayLink(target: self, selector: #selector(stepRowHeight(_:)))
        link.add(to: .main, forMode: .common)
        rowHeightAnimations[ObjectIdentifier(link)] = (animation, link)
    }

    func isAnimatingRowHeight(_ itemID: String) -> Bool {
        rowHeightAnimations.values.contains { $0.0.item.itemID == itemID }
    }

    private func stopRowHeightAnimation(for itemID: String) {
        for (id, entry) in rowHeightAnimations where entry.0.item.itemID == itemID {
            entry.1.invalidate()
            rowHeightAnimations.removeValue(forKey: id)
        }
    }

    @objc private func stepRowHeight(_ link: CADisplayLink) {
        guard let entry = rowHeightAnimations[ObjectIdentifier(link)] else {
            link.invalidate()
            return
        }
        let (animation, _) = entry
        let progress = min(1, max(0, (CACurrentMediaTime() - animation.start) / animation.duration))
        // Smoothstep, the same shape as ease-in-out.
        let eased = progress * progress * (3 - 2 * progress)
        let height = animation.from + (animation.to - animation.from) * eased
        if progress >= 1 {
            link.invalidate()
            rowHeightAnimations.removeValue(forKey: ObjectIdentifier(link))
            // The animation's final frame is already on screen. Committing it
            // keeps the row at this height when the display override is
            // cleared right after; parking it under the finger would collapse
            // the row to the pre-animation height.
            layout.applyMeasuredHeight(animation.to, for: animation.item.itemID,
                                       key: animation.key, commit: true)
            layout.clearStreamingHeight(for: animation.item.itemID)
        } else {
            layout.applyStreamingHeight(height, for: animation.item.itemID)
        }
    }

    private func settlePreferredHeights(for items: [TimelineListItem], attempt: Int,
                                        staleFits: [String: CGFloat],
                                        beforeHeights: [String: CGFloat]) {
        guard let content, attempt <= 9 else { return }
        // Same reason as the visible-cell settle: no layout work under the
        // finger; the scroll-end settle takes over. `isUserScrolling` also
        // covers the gate's test gesture, which has no native tracking.
        if isUserScrolling {
            return
        }
        notePreferred("pass")
        for item in items {
            notePreferred("item")
            // The official contract rows report their own height changes; the
            // controller's polling path must not race that write.
            guard !content.usesCellReportedHeight(for: item) else {
                notePreferred("cellReported"); continue
            }
            guard content.heightPolicy(for: item).acceptsPreferredHeight else {
                notePreferred("notInteractive"); continue
            }
            if isAnimatingRowHeight(item.itemID) { continue }
            guard let indexPath = indexPath(for: item) else {
                notePreferred("noIndexPath"); continue
            }
            guard let cell = collectionView.cellForItem(at: indexPath) else {
                notePreferred("noCell"); continue
            }
            let width = cell.contentView.bounds.width
            guard width > 0 else { notePreferred("zeroWidth"); continue }
            let fitting = cell.contentView.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel).height
            guard fitting > 0 else { notePreferred("zeroFitting"); continue }
            // Right after a content change the cell still hosts the previous
            // body; a fit that is exactly the height that body displayed is
            // that stale read, not the new height. Ignore it for the first
            // few passes and later take whatever the cell reports, so a row
            // that genuinely keeps its height cannot get stuck here.
            if attempt <= 6, let stale = staleFits[item.itemID],
               abs(fitting - stale) <= 0.5 {
                notePreferred("staleFit"); continue
            }
            let current = layout.attributes(for: item.itemID)?.frame.height ?? 0
            // Compare the height this pass would apply, not the raw fit: a
            // 16.33 pt fit rounds to the 17 pt frame, and comparing the raw
            // value kept requesting an apply that `applyPreferredHeight`
            // then rejected as "no delta" on every pass.
            let target = ceil(fitting)
            if abs(target - current) > 0.5 {
                notePreferred("applyRequested")
                let policy = content.heightPolicy(for: item)
#if DEBUG
                debugPreferredFitProbe.append("fit=\(fitting) target=\(target)"
                    + " current=\(current)")
                if debugPreferredFitProbe.count > 12 { debugPreferredFitProbe.removeFirst() }
#endif
#if AA_TIMELINE_PROBE
                TimelineProbeStore.shared.noteHeightChange(
                    itemID: item.itemID, item: item, old: current, new: target,
                    source: "preferredFit")
#endif
                if policy == .interactive,
                   let before = beforeHeights[item.itemID],
                   abs(target - before) >= 8 {
                    animateRowHeight(to: target, for: item,
                                     key: content.heightKey(for: item, width: columnWidth),
                                     from: before)
                } else {
                    layout.applyPreferredHeight(
                        target, for: item.itemID,
                        key: content.heightKey(for: item, width: columnWidth))
                    // The controller owns this correction path; force the
                    // layout pass so the new value is observable in the same
                    // turn.
                    collectionView.layoutIfNeeded()
                }
            } else {
                notePreferred("alreadyEqual")
            }
        }
        // Poll several frames: the hosting content can report its old size on
        // the first pass and the new size only after SwiftUI lays out.
        guard attempt < 9 else {
            // The correction window is over. Drop only this pass's records;
            // a queued apply may already have stored a newer height for the
            // same item, and that one belongs to its own settle.
            for (id, height) in beforeHeights
            where previousInteractiveHeights[id]?.height == height {
                previousInteractiveHeights.removeValue(forKey: id)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.settlePreferredHeights(for: items, attempt: attempt + 1,
                                         staleFits: staleFits,
                                         beforeHeights: beforeHeights)
        }
    }

    /// No legitimate timeline row is shorter than a text line. A value below
    /// this is the hosting probe or a pre-parse stack spacing, never a row.
    ///
    /// 8 is only the last resort, not the gate: the two pre-apply paths that
    /// write a `.measured` tier (`measureSynchronously`'s document and
    /// offscreen passes) pass `plausibleFloor(for:)` as their minimum, the
    /// same floor the visible-cell fit uses, because a row whose content has
    /// not laid out yet answers with its stack spacing — 10 pt on b2039
    /// (2026-12-06 07:29:39, six rows drawn into a 10 pt frame). Written as a
    /// measurement that value is self-locking: `set(.measured)` records the
    /// width, `resolvedHeight` returns the measured tier first, and
    /// `preferredLayoutAttributesFitting` then refuses to fit the cell again.
    private static let minimumPlausibleHeight: CGFloat = 8
    /// A pre-apply document measurement below this share of the content-aware
    /// estimate is the parsed prefix of a document whose blocks have not all
    /// arrived (see `measureSynchronously`). The estimate walks the same text,
    /// so a full parse agrees with it to within a factor; two is the most a
    /// partial parse can explain.
    private static let preApplyDocumentFloorRatio: CGFloat = 0.5
    private static let pendingMeasurementAttempts = 6
    private static let pendingMeasurementInterval = Duration.milliseconds(150)
    /// Rows farther than this above the viewport are left on their estimates.
    /// A history page inserts hundreds of unmeasured rows above the reading
    /// anchor; measuring each one offscreen rewrites the page's total height
    /// (one full layout pass per row) although none of them can be seen. The
    /// official transcript keeps such rows guessed until they enter the
    /// window. When the reader scrolls up, the drag-end pass measures the
    /// rows that came within this margin.
    private static let pendingMeasurementPrefetchMargin: CGFloat = 600
    /// Visible-cell settle passes. Textual parses Markdown off the main actor,
    /// so the cell's real height can arrive well after the first layout. The
    /// later passes cover a long reply on a busy main thread; a later scroll
    /// or `willDisplay` starts a fresh set if the content is still not parsed.
    /// Seconds, so a settle request can wake the ladder early without
    /// consuming the slot.
    private static let visibleCellSettleDelays: [TimeInterval] = [
        0, 0.08, 0.16, 0.32, 0.64, 1.2, 2, 3, 5,
        // One extra slot: a hosted row first seen in the last regular slot
        // still owes its one fallback fit one layout opportunity later.
        0.08
    ]

    private func validatedHeight(_ height: CGFloat?, minimum: CGFloat = 0) -> CGFloat? {
        guard let height, height.isFinite else { return nil }
        let floor = max(Self.minimumPlausibleHeight, minimum)
        guard height >= floor else { return nil }
        return ceil(height)
    }

    /// A fitting height far below the content-aware estimate is a pre-parse
    /// stack spacing, not a row. 20% leaves room for an over-estimating text
    /// model while rejecting the 2–20pt placeholders a multi-row VStack
    /// reports before Textual parses its Markdown.
    private func plausibleFloor(for item: TimelineListItem) -> CGFloat {
        guard let content else { return Self.minimumPlausibleHeight }
        return max(Self.minimumPlausibleHeight, content.estimateKind(for: item).height * 0.2)
    }

    /// A pre-apply measurement was refused by the row's floor, so the estimate
    /// stands until the visible cell fits. One line per refusal, throttled by
    /// the log's own dedupe: b2039 (2026-12-06 07:29:39) named six rows drawn
    /// into a 10 pt frame but not which pass wrote that height, and this says
    /// it. `path` is `document` or `offscreen`.
    private func notePreApplyHeightRejected(item: TimelineListItem, raw: CGFloat,
                                            floor: CGFloat, path: String) {
        notePreApplyHeightRejected(itemID: item.itemID, raw: raw, floor: floor, path: path)
    }

    private func notePreApplyHeightRejected(itemID: String, raw: CGFloat,
                                            floor: CGFloat, path: String) {
        guard ClientDiagnosticsLog.shared.isEnabled else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.measure.rejected",
            sessionID: diagnosticSessionID,
            detail: ["item": itemID,
                     "path": path,
                     "raw": String(format: "%.1f", raw),
                     "floor": String(format: "%.1f", floor)],
            dedupe: false)
    }

    private func measureSynchronously(_ items: [TimelineListItem], width: CGFloat) {
        guard let content, width > 0 else { return }

        // C5/M2: the assistant body is measured by the engine that renders it.
        // The cell only exists for items that got a real height here, so the
        // row never pairs a TextKit cell with an estimate.
        for item in items {
            // A pending row's height is a structured estimate, not a cell
            // fit. Its delivery transition can replace a file grid with a
            // failed card, so the new key must outrank the height the row is
            // currently displaying: `resolvedHeight` only prefers
            // measured/precalc tiers over an ever-displayed row's old height,
            // and an estimate alone would be ignored. Write the adapter's
            // pending estimate as a pre-calc for the new key (the pending row
            // has no cell self-measure to report one).
            if case .pending = item {
                let key = content.heightKey(for: item, width: width)
                // The precalc tier normally means a plain-text pre-calculation;
                // here it carries the pending row's structured estimate so it
                // outranks the ever-displayed height. Do not pin the generic
                // `.row` fallback: a pending record with no text and no
                // attachments (only reachable through an archive-restore
                // race) has no structured height to offer.
                if case let .fixed(height) = content.estimateKind(for: item),
                   !layout.heights.hasMeasuredOrPrecalcHeight(for: key) {
                    layout.heights.set(height, for: key, tier: .precalc)
                }
                documentHeights.removeValue(forKey: item.itemID)
                continue
            }
            // A tail that just emptied has an exact height (the 12/32
            // spacer). Write it for the new key even though the row was
            // displayed: the self-reporting path below deliberately keeps a
            // displayed row's old height until the cell reports, and for the
            // tail that old height is the queued bubble — the bottom would
            // then drop a bubble late (device 2026-11-14: "the page jumps
            // when a queued message is sent"). The cell's later self-report
            // still owns the final word.
            if case .tail = item, case let .fixed(height) = content.estimateKind(for: item) {
                let key = content.heightKey(for: item, width: width)
                if !layout.heights.hasMeasuredOrPrecalcHeight(for: key) {
                    layout.heights.set(height, for: key, tier: .precalc)
                }
                continue
            }
            // Official hosted-cell contract rows measure themselves once when
            // the cell materializes and report later changes through
            // `heightDidChange`; the controller must not mark them measured.
            // A never-displayed row may get a structured provisional for the
            // frames before that materialization; the provisional is not a
            // measurement, so the cell's self-measure still owns the final
            // height.
            if content.usesCellReportedHeight(for: item) {
                // A structured pre-apply value is only a placeholder for a row
                // the reader has never seen. For a displayed row it would
                // replace the height under the finger (the device report's
                // 1557.7 -> 56); that row keeps its displayed height until the
                // cell reports. Writing it under a gesture is safe here
                // because a never-displayed row is not on screen yet.
                let key = content.heightKey(for: item, width: width)
                if !layout.heights.hasEverBeenDisplayed(item.itemID) {
                    if let provisional = content.measuredCodeGroupHeight(for: item, width: width) {
                        layout.heights.set(provisional, for: key, tier: .provisional)
                    } else if let estimate = content.officialEstimateHeight(for: item, width: width) {
                        // No structural height yet (streaming/unparsed): the
                        // official line-count estimate replaces the layout's
                        // coarse `.row` 200 fallback for the frames before the
                        // cell's first fit.
                        layout.heights.set(estimate, for: key, tier: .estimate)
                    }
                }
                continue
            }
            // The Code page renders every message with its own row view, so
            // the TextKit branches below never see it. Measure the group from
            // the same parts the row draws, before the snapshot applies: a
            // settled row must never correct its height while the reader is
            // looking at it (device report 2026-10-23).
            if let exact = content.measuredCodeGroupHeight(for: item, width: width) {
                let key = content.heightKey(for: item, width: width)
                layout.heights.set(exact, for: key, tier: .measured)
                documentHeights.removeValue(forKey: item.itemID)
                continue
            }
            // C5/M4: the streaming row is measured by the same engine that
            // renders its settled blocks. The tail view is constrained to the
            // remainder, so the stored height is exact instead of an estimate.
            if let streaming = content.assistantStreamingDocument(for: item) {
                let key = content.heightKey(for: item, width: width)
                if layout.heights.hasMeasuredOrPrecalcHeight(for: key),
                   let cached = layout.heights.tieredHeight(for: key) {
                    documentHeights[item.itemID] = cached
                    continue
                }
                let raw = AssistantMarkdownTextLayout.measure(
                    streaming.document, width: width,
                    displayScale: traitCollection.displayScale)
                guard let height = validatedHeight(raw) else {
                    // A correction/recovery can briefly parse to an empty
                    // document. Drop the old height with the old document, or
                    // the data source would pair a TextKit cell with a stale
                    // frame that the visible-cell settle can never correct.
                    documentHeights.removeValue(forKey: item.itemID)
                    continue
                }
                layout.heights.set(height, for: key, tier: .measured)
                documentHeights[item.itemID] = height
                continue
            }
            // A deferred row's text is a summary, not its content. Measuring
            // it writes the summary's height as a `.measured` tier, which
            // self-locks until a new revision — and when the content lands
            // the row grows anyway. Leave it on the estimate.
            if content.isContentDeferred(for: item) { continue }
            guard let document = content.assistantMarkdown(for: item) else {
                // The row may have been a document on an earlier pass and lost
                // eligibility (streaming started, an attachment arrived, or a
                // file-change footer appeared). A stale entry here would make
                // the hosting path skip its own measurement.
                documentHeights.removeValue(forKey: item.itemID)
                continue
            }
            // A row that just handed over from the reveal must take the
            // measured static height in this same apply; the display override
            // from the streaming cell would otherwise win the first prepare.
            layout.discardStreamingHeight(for: item.itemID)
            let footerHeight = content.assistantFooter(for: item).map {
                AssistantFooterMetrics.groupSpacing + $0.height
            } ?? 0
            let key = content.heightKey(for: item, width: width)
            if layout.heights.hasMeasuredOrPrecalcHeight(for: key),
               let cached = layout.heights.tieredHeight(for: key) {
                documentHeights[item.itemID] = cached
                continue
            }
            let raw = AssistantMarkdownTextLayout.measure(
                document, width: width, displayScale: traitCollection.displayScale)
                + footerHeight
            // A document whose blocks have not all parsed measures to the
            // parsed prefix, not to the row. b2040 (2026-12-06 08:12:04)
            // showed seven rows laid out at 29 pt whose content was 99–292 pt,
            // and 29 passed `plausibleFloor` because that floor is 20% of the
            // content-aware estimate (≈145 pt here). A document measurement
            // below half the estimate is the parsed prefix, not a row: the
            // estimate walks the same text, so it can only be right to within
            // a factor, and a factor of two is the most a partial parse can
            // explain. Rejecting keeps the row on the estimate; the visible
            // cell's own fit supplies the real height.
            let estimateHeight = content.estimateKind(for: item).height
            let floor = max(plausibleFloor(for: item),
                            estimateHeight * Self.preApplyDocumentFloorRatio)
            guard let height = validatedHeight(raw, minimum: floor) else {
                notePreApplyHeightRejected(item: item, raw: raw, floor: floor,
                                           path: "document")
                continue
            }
            layout.heights.set(height, for: key, tier: .measured)
            documentHeights[item.itemID] = height
        }

        guard let measurer else { return }
        // A typography change re-keys every row in the same SwiftUI update that
        // calls this measurement, before the next layout pass. Sync the
        // measurer's traits now, or the new key caches an old-type height.
        if let hosted = measurer as? TimelineHostingHeightMeasurer {
            hosted.updateTraitOverrides(from: traitCollection)
        }
        let requests = items.compactMap { item -> TimelineMeasurementRequest? in
            // Already measured by TextKit 2 above.
            guard content.assistantMarkdown(for: item) == nil else { return nil }
            // Only plain text fits the synchronous offscreen pass. Textual
            // parses Markdown in a task that a hostless controller never runs
            // (the long-Markdown gate measured 2pt for 1471pt of content), so
            // a hosting pass for those rows is both wrong and wasted main
            // thread work. Their estimate stands until the visible cell fits.
            guard content.measurementContent(for: item) == .plainText else { return nil }
            // Same rule: a deferred row's text is a summary.
            guard !content.isContentDeferred(for: item) else { return nil }
            let key = content.heightKey(for: item, width: width)
            guard !layout.heights.hasMeasuredOrPrecalcHeight(for: key) else { return nil }
            return TimelineMeasurementRequest(itemID: item.itemID, key: key,
                content: content.measurementContent(for: item),
                isStreaming: streamingItemIDs.contains(item.itemID),
                estimatedCostMilliseconds: 0)
        }
        guard !requests.isEmpty else { return }
        let plan = measurementPipeline.plan(requests)
        // Built one by one: `Dictionary(uniqueKeysWithValues:)` traps on a
        // duplicate key, and a window with a repeated item id must not crash
        // the measurement pass.
        var floors: [String: CGFloat] = [:]
        floors.reserveCapacity(items.count)
        for item in items { floors[item.itemID] = plausibleFloor(for: item) }
        for request in plan.measureBeforeApply {
            // Async Markdown answers an offscreen pass with its pre-parse
            // stack spacing (measured 2.0pt for 1471pt of content). Never write
            // that as a row height; the estimate stands until the visible
            // cell reports its real fitting height. The measurer's own guard
            // only rejects `<= 1` (TimelineHostingHeightMeasurer.measure), so
            // the row's floor is what keeps a spacing answer out of the
            // measured tier, which self-locks once written.
            let floor = floors[request.itemID] ?? Self.minimumPlausibleHeight
            guard let raw = measurer.measure(itemID: request.itemID, width: width) else {
                continue
            }
            guard let height = validatedHeight(raw, minimum: floor) else {
                notePreApplyHeightRejected(itemID: request.itemID, raw: raw,
                                           floor: floor, path: "offscreen")
                continue
            }
            layout.heights.set(height, for: request.key, tier: .measured)
        }
    }

    private func schedulePendingMeasurements() {
        pendingMeasurementTask?.cancel()
        let pending = layout.pendingMeasurements
        guard !pending.isEmpty, columnWidth > 0 else { return }
        let width = columnWidth
        let viewportTop = viewport.offsetY + viewport.topInset
        // A history page's whole new prefix sits above the reading anchor.
        // Skip every row that is entirely above the viewport for that pass;
        // the prefetch margin applies to ordinary settles, where measuring a
        // row just above the top keeps the next scroll smooth.
        let prefetchMargin = historyPaging
            ? 0
            : max(Self.pendingMeasurementPrefetchMargin, viewport.visibleHeight * 1.5)
        let skipAbove = viewportTop - prefetchMargin
        // Same rule below the viewport: measuring a hundred rows that cannot
        // be seen yet is invisible work; they are measured when they approach.
        let skipBelow = viewportTop + viewport.visibleHeight + prefetchMargin
        pendingMeasurementTask = Task { @MainActor [weak self] in
#if AA_TIMELINE_PROBE
            let probeStart = CACurrentMediaTime()
            TimelineProbeStore.shared.enterSection("pendingMeasure")
            var probeMeasured = 0
            var probeSkipped = 0
            var probeScrolled = 0
            TimelineProbeStore.shared.noteHistory("pending-measure start n=\(pending.count)")
            defer {
                TimelineProbeStore.shared.noteHistory(
                    "pending-measure end n=\(pending.count) measured=\(probeMeasured) "
                    + "skipped=\(probeSkipped) scrolled=\(probeScrolled) "
                    + "ms=\(Int(((CACurrentMediaTime() - probeStart) * 1000).rounded()))")
                TimelineProbeStore.shared.noteScrollSegment("pendingMeasure.pass",
                                                             since: probeStart)
                TimelineProbeStore.shared.leaveSection()
            }
#endif
            if let self, let hosted = self.measurer as? TimelineHostingHeightMeasurer {
                hosted.updateTraitOverrides(from: self.traitCollection)
            }
            for item in pending {
                guard let self, !Task.isCancelled, self.currentItems.contains(item) else { return }
                guard let content = self.content else { return }
                // A page inserted above the reader leaves hundreds of rows
                // unmeasured. Measuring them offscreen is invisible work and
                // moves the page's estimated height one row at a time.
                if let attributes = self.layout.attributes(for: item.itemID),
                   attributes.frame.maxY < skipAbove || attributes.frame.minY > skipBelow {
#if AA_TIMELINE_PROBE
                    probeSkipped += 1
#endif
                    continue
                }
                // Hosted-contract rows are measured by their cell the first
                // time it materializes; there is nothing to do offscreen.
                if content.usesCellReportedHeight(for: item) {
#if AA_TIMELINE_PROBE
                    probeSkipped += 1
#endif
                    continue
                }
                // Parsing Markdown is main-thread work. A pending Code group
                // measured under a drag is the scroll jank the device reported
                // on 2026-10-23; the scroll-end callbacks start a fresh pass.
                if self.collectionView.isTracking || self.collectionView.isDecelerating {
#if AA_TIMELINE_PROBE
                    probeScrolled += 1
#endif
                    return
                }
                // A Code group's height comes from its own structural
                // measurement. A width or typography change re-keys it without
                // an apply that would carry the new measurement; settle it
                // here instead of leaving it on an estimate until the cell is
                // first seen.
                if let exact = content.measuredCodeGroupHeight(for: item, width: width) {
                    self.measurementPipeline.complete(item.itemID)
                    self.layout.applyMeasuredHeight(
                        exact, for: item.itemID,
                        key: content.heightKey(for: item, width: width))
#if AA_TIMELINE_PROBE
                    probeMeasured += 1
#endif
                    // One row per runloop turn; the next parse must not stack
                    // behind this one inside a single frame.
                    await Task.yield()
                    continue
                }
                // Async Markdown is settled by the visible cell, not by this
                // hostless loop; retrying an offscreen pass would only burn
                // main-thread layout for the same 2pt answer.
                guard content.measurementContent(for: item) == .plainText else {
#if AA_TIMELINE_PROBE
                    probeSkipped += 1
#endif
                    continue
                }
                let key = content.heightKey(for: item, width: width)
                // Retry briefly; a visible cell's async Markdown is settled by
                // the visible-cell passes instead of this offscreen loop.
                for attempt in 0..<Self.pendingMeasurementAttempts {
                    if let height = self.measuredHeight(for: item, width: width) {
                        self.measurementPipeline.complete(item.itemID)
                        self.layout.applyMeasuredHeight(height, for: item.itemID, key: key)
#if AA_TIMELINE_PROBE
                        probeMeasured += 1
#endif
                        break
                    }
                    if attempt < Self.pendingMeasurementAttempts - 1 {
                        try? await Task.sleep(for: Self.pendingMeasurementInterval)
                    }
                    if Task.isCancelled { return }
                }
                await Task.yield()
            }
        }
    }

    /// The visible cell is the only exact source for async content: Textual
    /// parses in a task an offscreen hosting controller never runs, so the
    /// offscreen pass sees only stack spacing. The official transcript's
    /// `ClaudeTranscriptUI.TranscriptCellHost.heightDidChange` reports the
    /// cell's real height; for the legacy (non-contract) rows AA polls the
    /// same `systemLayoutSizeFitting` the integration gate uses as its cell
    /// sample.
    private func measuredHeight(for item: TimelineListItem, width: CGFloat) -> CGFloat? {
        if let height = visibleCellFit(for: item) { return height }
        guard let measurer else { return nil }
        return validatedHeight(measurer.measure(itemID: item.itemID, width: width))
    }

    private func visibleCellFit(for item: TimelineListItem) -> CGFloat? {
        guard !navigationSuspended, let indexPath = indexPath(for: item),
              let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        return cellFit(cell, minimum: plausibleFloor(for: item))
    }

    private func cellFit(_ cell: UICollectionViewCell, minimum: CGFloat = 0) -> CGFloat? {
        let width = cell.contentView.bounds.width
        guard width > 0 else { return nil }
        let height = cell.contentView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel).height
        return validatedHeight(height, minimum: minimum)
    }

    /// The synchronously measured height of an M2 TextKit 2 row, or nil when
    /// the row is on the hosting path. The gate reads this to prove the first
    /// stored height is the measurement, not the estimate.
    func measuredTextKitHeight(for item: TimelineListItem) -> CGFloat? {
        documentHeights[item.itemID]
    }

    /// Re-measures one row on demand (the gate's async-Markdown settle step).
    func remeasure(_ item: TimelineListItem) {
        // A TextKit 2 row was measured before apply by the engine that renders
        // it; the visible-cell fit must not replace that measurement.
        guard documentHeights[item.itemID] == nil else { return }
        guard let content, columnWidth > 0 else { return }
        let width = columnWidth
        let key = content.heightKey(for: item, width: width)
        guard let height = measuredHeight(for: item, width: width) else { return }
        measurementPipeline.complete(item.itemID)
        if flightProbeActive { flightProbeHeightChanges += 1 }
        layout.applyMeasuredHeight(height, for: item.itemID, key: key)
    }

    /// The official `rowMeasured` path: the hosting geometry value is the
    /// measurement, not a trigger. `_GeometryActionModifier`'s action reads
    /// `GeometryProxy.size.height` (`0x100b7d97c` / `0x100d540ac`), adds the
    /// row's vertical margins (`0x1019edf08` → `0x1019ece34`) and the surface
    /// accepts it only when it differs (`0x101a4081c fcmp; cset ne`), writing
    /// it inside `UIView.performWithoutAnimation` (`0x101a3b660`).
    /// `CANONICAL/05-layout-scroll.md` §2.2 steps 4–5.
    private func hostedContentHeightReported(_ height: CGFloat, for item: TimelineListItem,
                                             reportedKey: TimelineHeightKey,
                                             reportedSignature: TimelineContentSignature) {
        guard let content, columnWidth > 0,
              height.isFinite, height > 0 else { return }
        // b1926: a report that arrives under the drawer is the row's first
        // real measurement; dropping it left the correction for after the
        // transition, where it moved a still page (see
        // `TimelineSuspendedHeightReport`).
        let suspendedAction = TimelineSuspendedHeightReport.action(
            navigationSuspended: navigationSuspended,
            enabled: TimelineSuspendedHeightLanding.enabled,
            firstPaintUnderTransition: firstPaintUnderTransition)
        if suspendedAction == .drop { return }
        guard let current = layout.heights.currentKey(for: item.itemID) else { return }
        // The cell's body belongs to the configuration that captured
        // `reportedKey`. A different current key normally means an apply
        // installed a new content revision and this cell still shows the
        // retired body; its geometry must not be written under the new
        // revision. The exception is a width/split-view/Dynamic-Type change,
        // which re-keys every row in `prepare` (official 0x101a3ff20) without
        // reconfiguring the cell: accept it only when the content signature
        // proves the body did not change. (Code `contentRevision` folds the
        // width into its digest, so it cannot be compared across a width
        // change — `TimelineChatContentAdapter.codeHeightDigest`.)
        let dimensionOnlyRekey = current.itemID == reportedKey.itemID
            && (current.width != reportedKey.width
                || current.dynamicType != reportedKey.dynamicType
                || current.typographyRevision != reportedKey.typographyRevision
                || current.layoutDirection != reportedKey.layoutDirection)
        guard current == reportedKey
            || (dimensionOnlyRekey && content.contentSignature(for: item) == reportedSignature)
        else { return }
        let key = current
        // Marked even when the value is unchanged: the geometry path reported
        // for this key, so the one-shot first-materialization fallback must
        // not fit the same row as well.
        hostedGeometryKeys[item.itemID] = key
        if suspendedAction == .park || suspendedAction == .parkAndLandSoon {
            // Newest value wins; the settle fallback fit stays off for this
            // key because the geometry path has reported it.
            pendingHostedReports[item.itemID] = PendingHostedReport(key: key, height: height)
            if suspendedAction == .parkAndLandSoon { scheduleSuspendedHeightLanding() }
            return
        }
        let driverMoving = anchorDriver?.state.motion == .easing
            || anchorDriver?.state.motion == .flying
        if driverMoving {
            // The programmatic-return spring owns the offset and re-reads the
            // live bottom every frame (`CANONICAL/05-layout-scroll.md` §6.4).
            // The height must land now — freezing it would freeze the target —
            // but it must not post an offset adjustment that fights the
            // spring. Official `rowMeasured` writes the height and lets the
            // Mover answer the placement. A content follow (`.easing`) keeps
            // its offset untouched. An explicit fly does compensate: a row
            // that starts above the viewport top grows upward
            // (`explicitFlyCorrection`), and the Mover reseeds from the moved
            // offset with its velocity. Suppressing it there shifted the
            // whole visible band by each entering row's estimate error —
            // the back-to-top glide's mid-air and post-landing jumps.
            pendingHostedReports[item.itemID] = nil
            applyHostedHeight(height, id: item.itemID, key: key,
                              suppressOffsetAdjustment: anchorDriver?.state.motion != .flying)
            return
        }
        if phase.phase == .animating {
            // Another native animation (status-bar scroll-to-top) owns the
            // offset. Keep the newest report and let the animation-end settle
            // pass apply it.
            pendingHostedReports[item.itemID] = PendingHostedReport(key: key, height: height)
            return
        }
        // A newer direct report supersedes anything parked for this row: a
        // later flush of the older value would otherwise shrink the row back.
        pendingHostedReports[item.itemID] = nil
        applyHostedHeight(height, id: item.itemID, key: key)
    }

    /// Non-animated write for one geometry report. The changed-only decision
    /// lives in `TimelineListLayout.applyMeasuredHeight`: an equal value takes
    /// its `delta <= 0.5` branch, which latches `isMeasured` (official
    /// `0x1019e0b10` sets it unconditionally; only the `starts` prefix sum is
    /// conditional) without moving the offset or invalidating anything.
    /// Dropping the equal value here left a row that entered with a structural
    /// provisional at `tier=provisional` forever — the 461 device defect
    /// (`g:msg_e83b5b4b`, h=957) that `14ce7862` fixed.
    ///
    /// The layout's baseline is the height `prepare` resolved for the row
    /// (cache then displayed), not the raw attribute frame: an application can
    /// have written the cache before the next `prepare` rebuilt the frame, and
    /// comparing against the stale frame would post the same delta twice.
    private func applyHostedHeight(_ height: CGFloat, id: String, key: TimelineHeightKey,
                                   suppressOffsetAdjustment: Bool = false) {
        guard layout.heights.currentKey(for: id) == key else { return }
        if flightProbeActive { flightProbeHeightChanges += 1 }
        UIView.performWithoutAnimation {
            layout.applyMeasuredHeight(
                height, for: id, key: key,
                suppressOffsetAdjustment: suppressOffsetAdjustment,
                probeSource: "rowMeasured")
        }
    }

    /// b1926: lands the geometry reports parked during the first paint under
    /// a transition on the next run-loop turn (coalesced: one write for every
    /// row that reported in the same pass). The driver's instant landing
    /// re-answers an `.end` placement in the same write, so the correction is
    /// absorbed while the drawer still moves instead of after it settles.
    private func scheduleSuspendedHeightLanding() {
        guard !suspendedHeightLandingScheduled else { return }
        suspendedHeightLandingScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.suspendedHeightLandingScheduled = false
            // A resume in the meantime already landed them with the window.
            guard self.navigationSuspended, self.firstPaintUnderTransition,
                  !self.pendingHostedReports.isEmpty,
                  self.isViewLoaded, self.collectionView != nil else { return }
            // Inside a snapshot transaction the reports stay parked; the next
            // report schedules another landing and the resume flush is the
            // backstop.
            guard !self.isPerformingSnapshot else { return }
            self.landPendingHostedReports(reason: "firstPaint")
        }
    }

    /// Writes every parked geometry report in one pass and lets the driver
    /// place an `.end` page against the new heights in the same write.
    private func landPendingHostedReports(reason: String) {
        guard !pendingHostedReports.isEmpty, let collectionView else { return }
        let count = pendingHostedReports.count
        let offsetBefore = collectionView.contentOffset.y
        let heightBefore = layout.contentHeight
        if let driver = anchorDriver {
            driver.landContentInstantly {
                applyPendingHostedReports()
                collectionView.layoutIfNeeded()
            }
        } else {
            applyPendingHostedReports()
            collectionView.layoutIfNeeded()
        }
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.settle.offset",
            sessionID: diagnosticSessionID,
            detail: ["phase": "land",
                     "reason": reason,
                     "rows": String(count),
                     "offsetBefore": String(format: "%.2f", offsetBefore),
                     "offsetAfter": String(format: "%.2f", collectionView.contentOffset.y),
                     "contentDelta": String(format: "%.2f", layout.contentHeight - heightBefore)],
            dedupe: false)
        scheduleBlankViewportCheck("land." + reason)
    }

    /// b1927: a viewport inside the content with no visible cell is the blank
    /// page of the b1926 report (03:45, cached session, only the return
    /// control on screen). Log the geometry, try a layout pass, and fall back
    /// to the newest rows rather than leave the reader on an empty page.
    func scheduleBlankViewportCheck(_ source: String) {
        guard !blankCheckScheduled else { return }
        blankCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.blankCheckScheduled = false
            self.checkBlankViewport(source)
        }
    }

    private func checkBlankViewport(_ source: String) {
        if source == "blank", isViewLoaded, collectionView != nil {
            // The probe saw a frozen hole; say which gate keeps the repair
            // from running so the next log names it.
            var gates: [String] = []
            if navigationSuspended { gates.append("suspended") }
            if isPerformingSnapshot { gates.append("snapshot") }
            if isHistoryPrependActive { gates.append("prepend") }
            if phase.userIsScrolling { gates.append("scrolling") }
            if phase.phase == .animating { gates.append("animating") }
            if !gates.isEmpty {
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.viewport.blank", sessionID: diagnosticSessionID,
                    detail: ["source": source, "skipped": gates.joined(separator: ",")],
                    severity: "warn", dedupe: false)
            }
        }
        guard isViewLoaded, let collectionView, collectionView.window != nil,
              !navigationSuspended, !isPerformingSnapshot, !isHistoryPrependActive,
              !phase.userIsScrolling, phase.phase != .animating,
              currentItems.count > 1,
              layout.contentHeight > collectionView.bounds.height else { return }
        // b1939 (user 2026-12-03 10:02): after a back-to-top history page the
        // anchor row and everything under it had no cell — one prepended row
        // on screen, a ~536 pt hole, frozen until the reader scrolled. The
        // old guard only fired with zero visible items, so the one cell above
        // the anchor kept it from ever running. A hole of a third of the
        // band is a blank too.
        let before = visibleCoverage()
        let emptyBefore = collectionView.indexPathsForVisibleItems.isEmpty
        guard emptyBefore || before.hole.largest >= max(120, before.band / 3) else { return }
        var detail: [String: String] = [
            "source": source,
            "off": String(Int(collectionView.contentOffset.y.rounded())),
            "contentH": String(Int(layout.contentHeight.rounded())),
            "csH": String(Int(collectionView.contentSize.height.rounded())),
            "boundsH": String(Int(collectionView.bounds.height.rounded())),
            "insetTop": String(Int(collectionView.adjustedContentInset.top.rounded())),
            "items": String(currentItems.count),
        ]
        // Root-cause hints: does the layout know rows for the band (then the
        // collection view never materialized them) or not (stale layout)?
        let band = CGRect(x: 0, y: collectionView.contentOffset.y,
                          width: collectionView.bounds.width,
                          height: collectionView.bounds.height)
        detail["holeBefore"] = String(Int(before.hole.largest.rounded()))
        detail["holeYBefore"] = String(Int((before.hole.largestStart - collectionView.contentOffset.y).rounded()))
        detail["cellsBefore"] = String(before.cells)
        detail["hiddenBefore"] = String(before.hidden)
        detail["undrawnBefore"] = String(before.undrawn)
        detail["attrsInBand"] = String(layout.layoutAttributesForElements(in: band)?.count ?? -1)
        detail["indexPathsBefore"] = String(collectionView.indexPathsForVisibleItems.count)
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.layoutIfNeeded()
        var after = visibleCoverage()
        if after.hole.largest >= TimelineBlankCoverage.minimumHole {
            // A cell that is on screen but bound to the wrong item (or none)
            // draws nothing; rebind through the data source.
            syncVisibleCellFrames(forceHosted: true, layoutNow: true)
            after = visibleCoverage()
            detail["rebind"] = "1"
        }
        detail["holeAfter"] = String(Int(after.hole.largest.rounded()))
        detail["cellsAfter"] = String(after.cells)
        if !collectionView.indexPathsForVisibleItems.isEmpty {
            detail["recovered"] = after.hole.largest < TimelineBlankCoverage.minimumHole
                ? "layout" : "partial"
        } else if emptyBefore {
            detail["recovered"] = "bottom"
            requestBottom(animated: false, forced: true, source: "blank-recover")
        } else {
            detail["recovered"] = "none"
        }
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.viewport.blank", sessionID: diagnosticSessionID,
            detail: detail, severity: "warn", dedupe: false)
    }

    /// Make UIKit build cells for the band the reader is looking at now. A
    /// content-offset write inside a snapshot update (history placement,
    /// window fill) leaves UICollectionView's visible cells keyed to the
    /// update's rect and nothing marked dirty, so a later `layoutIfNeeded`
    /// does nothing — the frozen blank under a freshly loaded page. Mark
    /// layout dirty first; if a hole is still there the layout's per-rect
    /// answer is stale, so rebuild it. Never moves the offset, so it is safe
    /// during history settling.
    func rematerializeVisibleBand(_ reason: String) {
        guard isViewLoaded, let collectionView, collectionView.window != nil,
              !navigationSuspended, !isPerformingSnapshot,
              currentItems.count > 1 else { return }
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
        let before = visibleCoverage()
        guard before.hole.largest >= max(120, before.band / 3) else { return }
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.layoutIfNeeded()
        syncVisibleCellFrames(forceHosted: true, layoutNow: true)
        let after = visibleCoverage()
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.viewport.rematerialize", sessionID: diagnosticSessionID,
            detail: ["reason": reason,
                     "off": String(Int(collectionView.contentOffset.y.rounded())),
                     "holeBefore": String(Int(before.hole.largest.rounded())),
                     "holeAfter": String(Int(after.hole.largest.rounded())),
                     "cellsBefore": String(before.cells),
                     "cellsAfter": String(after.cells)],
            severity: "warn", dedupe: false)
    }

    /// The visible band's coverage by drawn cells — shared by the
    /// `timeline.blank` probe and the blank-viewport recovery.
    private func visibleCoverage() -> (hole: TimelineBlankCoverage.Hole, band: CGFloat,
                                       cells: Int, hidden: Int, undrawn: Int) {
        guard let collectionView else {
            return (TimelineBlankCoverage.Hole(total: 0, largest: 0, largestStart: 0), 0, 0, 0, 0)
        }
        let inset = collectionView.adjustedContentInset
        let offsetY = collectionView.contentOffset.y
        let contentH = layout.contentHeight
        let visibleMinY = max(0, offsetY + inset.top)
        let visibleMaxY = min(contentH, offsetY + collectionView.bounds.height - inset.bottom)
        var covered: [(minY: CGFloat, maxY: CGFloat)] = []
        var cells = 0, hidden = 0, undrawn = 0
        for cell in collectionView.visibleCells {
            guard !cell.isHidden && cell.alpha > 0.01 else { hidden += 1; continue }
            cells += 1
            let host = cell.contentView
            let drawn = cell.contentConfiguration != nil
                && !host.isHidden && host.alpha > 0.01
                && host.bounds.height >= 1 && host.bounds.width >= 1
            if drawn || cell.frame.height < 8 {
                covered.append((cell.frame.minY, cell.frame.maxY))
            } else {
                undrawn += 1
            }
        }
        let hole = TimelineBlankCoverage.hole(visibleMinY: visibleMinY,
                                              visibleMaxY: visibleMaxY, covered: covered)
        return (hole, max(0, visibleMaxY - visibleMinY), cells, hidden, undrawn)
    }

    /// Applies the reports parked while a programmatic return owned the
    /// offset. Keys a later apply retired are dropped instead of being
    /// written under the new revision.
    private func applyPendingHostedReports() {
        guard !pendingHostedReports.isEmpty else { return }
        let reports = pendingHostedReports
        pendingHostedReports.removeAll()
        for (id, report) in reports {
            applyHostedHeight(report.height, id: id, key: report.key)
        }
    }

    /// Every visible legacy row may correct its height after the cell has
    /// rendered; this is their equivalent of the official cell's
    /// `heightDidChange`. The hosted-contract rows do not use this path: their
    /// geometry report is the measurement. Passes stop as soon as each visible
    /// cell's fitting height equals its frame; a pre-parse cell keeps them
    /// alive until the last pass.
    ///
    /// An apply must not restart the ladder. At the streaming frame rate the
    /// old unconditional restart cancelled the pass the previous apply had
    /// scheduled, so only the zero-delay pass ever ran and the later reads
    /// never happened (the two-pass confirmation could never be satisfied).
    /// A running ladder re-reads every visible cell each pass, which covers
    /// the content the apply introduced; a request that arrives between
    /// passes only wakes it early, it does not reset the schedule.
    private func scheduleVisibleCellSettle() {
        guard visibleCellSettleTask == nil else {
            visibleCellSettleNudged = true
            return
        }
        visibleCellSettleNudged = false
        visibleCellSettleGeneration &+= 1
        let generation = visibleCellSettleGeneration
        visibleCellSettleTask = Task { @MainActor [weak self] in
            defer { self?.clearVisibleCellSettleTask(generation: generation) }
            for delay in Self.visibleCellSettleDelays {
                guard let self, !Task.isCancelled else { return }
                // One wall-clock slot per scheduled pass. A settle request
                // inside the slot runs an extra pass but does NOT consume the
                // slot: at the streaming frame rate the old loop advanced one
                // delay per apply, so the 640 ms+ passes never survived a
                // burst.
                let slotEnd = CACurrentMediaTime() + delay
                while true {
                    guard !Task.isCancelled else { return }
                    guard await self.awaitSettleSlot(until: slotEnd) else { return }
                    guard self.visibleCellSettleGeneration == generation,
                          !self.navigationSuspended else { return }
                    // This pass consumes the wake signal; a request that
                    // arrives during the pass stays pending for the next one.
                    self.visibleCellSettleNudged = false
#if AA_TIMELINE_PROBE
                    let probeSettle = CACurrentMediaTime()
                    TimelineProbeStore.shared.enterSection("settle")
#endif
                    let settleResult = self.settleVisibleCellHeightsOnce()
#if AA_TIMELINE_PROBE
                    TimelineProbeStore.shared.noteScrollSegment("settle.pass", since: probeSettle)
                    TimelineProbeStore.shared.leaveSection()
#endif
                    if !settleResult { return }
                    if CACurrentMediaTime() >= slotEnd { break }
                }
            }
        }
    }

    /// Waits for one ladder slot. Returns `false` when the task must stop;
    /// `true` when a pass may run — either the slot elapsed or a settle
    /// request woke the ladder for an early pass. Sliced so a request does not
    /// wait out a multi-second delay; the slices do no layout work.
    private func awaitSettleSlot(until end: TimeInterval) async -> Bool {
        let slice: TimeInterval = 0.02
        while true {
            if Task.isCancelled { return false }
            if visibleCellSettleNudged || navigationSuspended { return true }
            let remaining = end - CACurrentMediaTime()
            if remaining <= 0 { return true }
            try? await Task.sleep(for: .seconds(min(remaining, slice)))
        }
    }

    private func clearVisibleCellSettleTask(generation: Int) {
        guard visibleCellSettleGeneration == generation else { return }
        visibleCellSettleTask = nil
        // A request that arrived just as the ladder finished could not start
        // a new one while this task still occupied the slot. Hand it over
        // instead of dropping the pass.
        if visibleCellSettleNudged, !navigationSuspended {
            scheduleVisibleCellSettle()
        }
    }

    /// Returns false when every visible cell already matches its frame, so
    /// the caller can stop. A visible cell whose Markdown has not parsed yet
    /// (no plausible fitting height) keeps the passes alive.
    private func settleVisibleCellHeightsOnce() -> Bool {
        // A programmatic return owns the offset until it lands. Applying a
        // row correction inside that animation would add a second offset
        // change; the animation-end callback starts a fresh settle instead,
        // which also flushes the geometry reports parked meanwhile.
        guard phase.phase != .animating else { return false }
        guard let content, !navigationSuspended, columnWidth > 0,
              !collectionView.indexPathsForVisibleItems.isEmpty else { return false }
        applyPendingHostedReports()
        // The official `rowMeasured` write has no proven finger gate
        // (`0x1019e0b10`; `EVIDENCE/round19/streaming.md` §1.5): hosted growth
        // lands during a drag/deceleration through
        // `hostedContentHeightReported` when it cannot move content above the
        // row; growth entirely above the viewport parks for the drag-end
        // correction. This legacy polling pass would have to fit every visible
        // cell to see anything else, which is the device's 2026-10-23 scroll
        // stutter, and a shrink is parked until the gesture ends anyway. Keep
        // the passes alive and do no fitting under the finger.
        // `isUserScrolling` also covers the gate's test gesture, which has no
        // native tracking.
        let browsing = isUserScrolling
        var needsMore = false
        for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
            guard currentItems.indices.contains(indexPath.item),
                  let cell = collectionView.cellForItem(at: indexPath) else { continue }
            let item = currentItems[indexPath.item]
            if content.usesCellReportedHeight(for: item) {
                // The hosting geometry value is the measurement
                // (`CANONICAL/05-layout-scroll.md` §2.2). Its changed-only
                // write happens in `hostedContentHeightReported`; this pass
                // keeps only the one-shot first-materialization fallback for
                // a cell whose SwiftUI content has not completed a layout
                // pass, so no geometry arrived yet.
                if browsing { needsMore = true; continue }
                // Official 0x101a39244: the cell self-measures only while
                // `isMeasured == false`, once per width. Check the item-level
                // flag before building the key: a Code key hashes the whole
                // streaming text, and a measured row must not pay that on
                // every settle pass.
                if layout.heights.isMeasured(itemID: item.itemID, width: columnWidth) {
                    continue
                }
                let key = content.heightKey(for: item, width: columnWidth)
                if hostedGeometryKeys[item.itemID] == key { continue }
                if hostedFallbackFitWidths[item.itemID] == key.width { continue }
                // Wait for one more layout opportunity before the single
                // fallback fit: the first pass after configuration can still
                // read the pre-layout skeleton (458 probe: 598 → 54 → 598),
                // and unlike the old two-pass confirmation there is no second
                // fit to reject that value.
                let now = CACurrentMediaTime()
                if let firstSeen = hostedFallbackFirstSeenAt[item.itemID] {
                    guard now - firstSeen >= 0.05 else {
                        needsMore = true
                        continue
                    }
                } else {
                    hostedFallbackFirstSeenAt[item.itemID] = now
                    needsMore = true
                    continue
                }
                // No estimate floor: a genuinely short row (a collapsed tool
                // header) is legitimate.
                guard let height = cellFit(cell) else {
                    needsMore = true
                    continue
                }
                // The fit lays out the hosting subtree; a geometry action can
                // have landed a fresher, content-derived value while it ran.
                // Never overwrite that with a possibly pre-layout fit.
                if layout.heights.isMeasured(itemID: item.itemID, width: key.width)
                    || hostedGeometryKeys[item.itemID] == key {
                    continue
                }
                hostedFallbackFitWidths[item.itemID] = key.width
                // Even a fit equal to the current height is a measurement:
                // `applyMeasuredHeight`'s delta<=0.5 branch latches
                // `isMeasured` (official 0x1019e0ba0).
                layout.applyMeasuredHeight(height, for: item.itemID, key: key,
                                           probeSource: "cellFit")
                needsMore = true
                continue
            }
            // A streaming row's visible height is the reveal override; the
            // stored measurement must not chase it frame by frame.
            if layout.hasStreamingHeight(for: item.itemID) { continue }
            if browsing { needsMore = true; continue }
            // TextKit 2 rows were measured before apply with the same engine
            // the cell renders; the visible-fit loop must not second-guess it.
            if documentHeights[item.itemID] != nil { continue }
            // Leave a row that is mid-animation alone: re-fitting it would
            // restart the animation from its current frame and stretch it.
            if isAnimatingRowHeight(item.itemID) { continue }
            guard let height = cellFit(cell, minimum: plausibleFloor(for: item)) else {
                // Pre-parse stack spacing or a probe: wait for the async content.
                needsMore = true
                continue
            }
            let key = content.heightKey(for: item, width: columnWidth)
            let current = layout.attributes(for: item.itemID)?.frame.height ?? 0
            guard abs(height - current) > 0.5 else { continue }
            measurementPipeline.complete(item.itemID)
            let policy = content.heightPolicy(for: item)
            // UIKit may already have adopted the fitted height during the
            // update; decide from the height the reader last saw. The record
            // expires: a scroll-driven first measurement later must not
            // animate from a content change the reader never saw move.
            let before = previousInteractiveHeights[item.itemID]
            let fresh = before.map {
                CACurrentMediaTime() - $0.recordedAt <= Self.preChangeRecordLifetime
            } ?? false
#if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteHeightChange(
                itemID: item.itemID, item: item, old: current, new: height,
                source: "visibleFit")
#endif
            if policy == .interactive, let before, fresh,
               abs(height - before.height) >= 8 {
                // UIKit does not animate frames set through a custom layout's
                // invalidation; drive the height per frame instead.
                animateRowHeight(to: height, for: item, key: key, from: before.height)
            } else {
                layout.applyMeasuredHeight(height, for: item.itemID, key: key)
            }
            needsMore = true
        }
        return needsMore
    }

    // MARK: - Visible cell frame sync

    /// The layout invalidates the changed row and every visible row below it,
    /// but a path that moves rows without that context — a cleared streaming
    /// override, a window-prefix change — can leave a cell at its previous
    /// frame. The reader sees the cells overlap and the text draw over itself
    /// (device probe 2026-10-23: seven samples, 42 pt overlap).
    ///
    /// One visible-only check after each settled layout pass closes that gap.
    /// It never runs during a drag and only names cells that disagree with the
    /// layout's own attributes, so a converged list costs one comparison per
    /// visible row.
    private func scheduleVisibleCellFrameSync(delay: TimeInterval = 0.05) {
        guard !cellFrameSyncScheduled else { return }
        cellFrameSyncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.cellFrameSyncScheduled = false
#if AA_TIMELINE_PROBE
            let probeSync = CACurrentMediaTime()
            TimelineProbeStore.shared.enterSection("frameSync")
#endif
            self.syncVisibleCellFrames()
#if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteScrollSegment("frameSync.pass", since: probeSync)
            TimelineProbeStore.shared.leaveSection()
#endif
        }
    }

    /// `forceHosted` runs right after a structural window change. UIKit can
    /// move a hosted cell to another index path without rebinding it there;
    /// the cell keeps the previous item's content and frame, and its 53 pt of
    /// content sits in a 1821 pt frame — most of the viewport blank (device
    /// probe 2026-10-31 05:56: a window trim at 18.23 left frameH=1821,
    /// fit=53, visible=1). Hosted rows normally own their frames through
    /// height reports, so only this forced pass checks them; a cell whose
    /// configured item does not match its index path is reconfigured.
    ///
    /// The plain pass must not create collection-view updates: an apply lands
    /// several times a second, and a reconfigure inside the keyboard/composer
    /// inset animation made the bottom follow lose its `.end` placement (pp
    /// device report 2026-10-31 06:26: the page stayed mid-air after the
    /// keyboard collapsed). Only the forced structural pass rebinds.
    private func syncVisibleCellFrames(forceHosted: Bool = false,
                                       layoutNow: Bool = false) {
        guard isViewLoaded, !navigationSuspended, !isPerformingSnapshot,
              phase.phase != .animating, !collectionView.isTracking,
              !collectionView.isDecelerating else { return }
        var stale: [IndexPath] = []
        var wrongContent: [(indexPath: IndexPath, item: TimelineListItem)] = []
        for indexPath in collectionView.indexPathsForVisibleItems {
            // The committed snapshot is the truth for what this index path
            // should show; `currentItems` is only the last array handed to the
            // data source and can be one update ahead of it.
            guard let item = dataSource.itemIdentifier(for: indexPath) else { continue }
            guard let cell = collectionView.cellForItem(at: indexPath),
                  let attributes = layout.layoutAttributesForItem(at: indexPath) else { continue }
            var contentMismatch = false
            if forceHosted, let hosting = cell as? TimelineHostingCell,
               hosting.itemID != item.itemID {
                // A nil id is a visible cell whose configuration never ran;
                // it draws nothing, which is exactly the blank this repairs.
                wrongContent.append((indexPath, item))
                contentMismatch = true
            }
            // Hosted-contract rows invalidate their own row and the rows below
            // when a height lands; a frame-sync pass here would race it.
            if !forceHosted, !contentMismatch, let content,
               content.usesCellReportedHeight(for: item) { continue }
            if abs(cell.frame.minY - attributes.frame.minY) > 0.5
                || abs(cell.frame.height - attributes.frame.height) > 0.5 {
                stale.append(indexPath)
            }
        }
#if AA_TIMELINE_PROBE
        if !wrongContent.isEmpty || (forceHosted && !stale.isEmpty) {
            TimelineProbeStore.shared.noteHistory(
                "cell reconcile rebind=\(wrongContent.count) frame=\(stale.count) "
                + "force=\(forceHosted ? 1 : 0)")
        }
#endif
        if !wrongContent.isEmpty {
            // A diffable data source owns cell configuration: calling
            // `collectionView.reconfigureItems(at:)` directly trips UIKit's
            // assertion (the b1067/b1068 crash class; the simulator gate
            // crashed here from `toolStorm`, run 42498517710). Reconfigure the
            // same identities through the data source — the apply rebinds the
            // cells on the next update cycle, still before the frame the
            // reader would see.
            // Every entry was read from the committed snapshot, so these
            // identifiers are exactly what `snapshot()` holds.
            let wrongItems = wrongContent.map(\.item)
            if !wrongItems.isEmpty {
                isPerformingSnapshot = true
                var rebind = dataSource.snapshot()
                rebind.reconfigureItems(wrongItems)
                dataSource.apply(rebind, animatingDifferences: false) { [weak self] in
                    guard let self else { return }
                    self.isPerformingSnapshot = false
                    self.performPendingSnapshotUpdate()
                }
            }
        }
        guard !stale.isEmpty else {
            if layoutNow { collectionView.layoutIfNeeded() }
            return
        }
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateItems(at: stale)
        collectionView.collectionViewLayout.invalidateLayout(with: context)
        if layoutNow { collectionView.layoutIfNeeded() }
    }

    // MARK: - Viewport and bottom

    private var columnWidth: CGFloat {
        TimelineListMetrics.column(containerWidth: collectionView?.bounds.width ?? 0).width
    }

    /// The tail cell's current laid-out height, for the queue handoff
    /// diagnostics. Nil until the tail is in the applied snapshot.
    func tailCellHeight() -> CGFloat? {
        guard collectionView != nil, dataSource != nil else { return nil }
        guard let index = dataSource.snapshot().indexOfItem(.tail) else { return nil }
        return collectionView.layoutAttributesForItem(
            at: IndexPath(item: index, section: 0))?.frame.height
    }

    var viewport: TimelineViewport {
        TimelineViewport(contentHeight: layout.contentHeight,
            containerHeight: collectionView.bounds.height,
            topInset: collectionView.adjustedContentInset.top,
            bottomInset: collectionView.adjustedContentInset.bottom,
            offsetY: collectionView.contentOffset.y,
            // Official one-physical-pixel tolerances use the screen scale
            // (CANONICAL/05-layout-scroll.md §6–7; part-ag §1.3), not the
            // Retina-2 fallback the geometry wrapper has to assume.
            displayScale: traitCollection.displayScale)
    }

    var bottomShortfall: CGFloat {
        max(0, layout.contentHeight - viewport.visibleBottom)
    }

    /// The host-side judgement the official `ScrollDownIndicator` receives
    /// through `hidden` (the view has no threshold of its own, part-u §5.1).
    ///
    /// The official predicate is `target − visibleBottom > 1 physical pixel`
    /// (`0x1019ddbf0`). AA needs a wider product dead zone: an animated
    /// return can rest about one physical pixel short of the layout's end
    /// (gate 600 measured 0.333 pt on a 3× simulator), and a keyboard/composer
    /// inset cycle can leave a few points of residual while the page still
    /// looks bottomed out (pp device report 2026-10-27: the control showed at
    /// the bottom after a keyboard round trip). Sixteen points is about one
    /// line of text — the smallest remaining travel a reader would notice.
    /// The official host threshold is U.
    private static let scrollDownIndicatorDeadZone: CGFloat = 16

    /// The driver owns the "at the end" truth. While it is following (or a
    /// return is on its way), the page is bottomed out by definition, so a
    /// transient inset residual must not summon the control. If a return
    /// genuinely fails, the reader can scroll once to leave `.end` and the
    /// control returns.
    private var isFollowingEnd: Bool {
        anchorDriver?.state.placement == .end
    }

    var canScrollDown: Bool {
        // `onControllerReady` fires before SwiftUI first loads the controller's
        // view, and `viewport` dereferences the implicitly-unwrapped
        // `collectionView` (nil until `viewDidLoad`). Build 601 crashed here
        // when the product bridge read this from attach; answer safely and let
        // the first viewport publication deliver the real value.
        guard isViewLoaded, !isFollowingEnd else { return false }
        return viewport.isMeasured
            && bottomShortfall > Self.scrollDownIndicatorDeadZone
    }

    /// The floating return control also hides while the drawer owns
    /// navigation, matching the old page's return pill.
    var showsScrollDownIndicator: Bool {
        canScrollDown && !navigationSuspended
    }

    private func publishViewport() {
        let next = viewport
        guard next.isMeasured else { return }
        guard next != lastPublishedViewport else { return }
        lastPublishedViewport = next
        onViewportChanged?(next)
        publishScrollDownIndicator()
        noteOpeningBottomSettled(next)
        noteOpeningPlaced(next)
        maybeAutoLoadOlder(next)
        maybeAutoLoadLatest(next)
    }

    /// Called by the bridge after a history/window flag changes. A viewport
    /// that is already parked at an edge would otherwise never re-publish and
    /// miss the new loadable edge.
    func requestOlderIfNearTop() {
        guard isViewLoaded else { return }
        maybeAutoLoadOlder(viewport)
    }

    func requestLatestIfAtBottom() {
        guard isViewLoaded else { return }
        maybeAutoLoadLatest(viewport)
    }

    /// The top trigger is one-shot: it disarms when it fires and only re-arms
    /// once a viewport sits more than the near-top margin below the top. If
    /// the bridge rejects the request before a read starts, nothing moves the
    /// viewport, so the latch would stay disarmed and the reader would have to
    /// tap the prompt. The bridge calls this on its early-exit guards.
    func rearmOlderAutoLoad() {
        // Re-arm only the shot: no intent bump (nothing was requested and
        // refused), no opening-gate release (the opening still owns the
        // position).
        pagingPolicy.noteViewportLeftTop()
    }

    /// Re-arms the one-shot bottom trigger when the bridge could not start the
    /// read yet (the opening path was still in flight).
    func rearmLatestAutoLoad() {
        latestAutoLoadSuppressed = false
        latestAutoLoadNeedsNewBottomVisit = false
        latestAutoLoadArmed = true
    }

    /// A history page is about to change the window. The reader asked for
    /// older rows, not for a latest replacement; a short page will make the
    /// viewport look "at bottom" but must not auto-load latest.
    func requireNewBottomVisitForLatest() {
        latestAutoLoadNeedsNewBottomVisit = true
        latestAutoLoadSuppressed = true
        latestAutoLoadArmed = false
    }

    /// The reader explicitly tapped the latest prompt; that is a real request
    /// and overrides the post-history guard.
    func allowLatestAfterHistoryGesture() {
        latestAutoLoadNeedsNewBottomVisit = false
        latestAutoLoadSuppressed = false
        latestAutoLoadArmed = false
    }

    /// A latest read just finished with the newer edge still incomplete (a
    /// stale local-first page). Do not immediately start the same read again
    /// from the bottom trigger; the background reconcile owns it now.
    func suppressLatestAutoLoad() {
        latestAutoLoadSuppressed = true
        latestAutoLoadArmed = false
    }

    /// True while a history prepend still owes a scroll correction. Auto-paging
    /// must not start from a transient viewport produced by that apply.
    var isHistoryPrependActive: Bool {
        historyPaging || historyAnchorSettling
            || insertionProjection != nil || !layout.insertionOwedIsSettled
    }

    /// Start the official-style history paging mode. The bridge calls this
    /// before the page request; the adapter calls `beginHistoryRequest` when
    /// the page arrives, which marks `historyPageArriving`.
    func beginHistoryPaging(anchorRowID: String? = nil) {
        guard TimelineHistoryAnchorMode.enabled else { return }
        // Asking for older rows is reader intent: an armed bottom return from
        // an earlier load-latest must not fire while the reader is in history.
        // Only the generation moves; the near-top latch stays gesture-owned
        // so a quiet settle cannot restart auto-paging.
        pagingPolicy.noteHistoryPaging()
        // A page can arrive inside the previous page's 600 ms settle window.
        // Ending the settle below cancels its task, so the owed placement
        // correction would never run and the reading row would drift up by
        // the page's height on every page (b750 report: viewport pinned at
        // the top through four consecutive pages, offset never moved).
        if historyAnchorSettling {
            enforceSettledHistoryPlacement()
        }
        endHistoryAnchorSettling()
        requireNewBottomVisitForLatest()
        historyPagingTimeout?.cancel()
        historyBeginContentHeight = layout.contentHeight
        historyPageCycleOpen = true
        historyPaging = true
        historyPageArriving = false
        historyAnchorItemID = nil
        historyAnchorSuccessor = nil
        historyAnchorRowID = anchorRowID
        historyAnchorOrderSeq = anchorRowID.flatMap { content?.orderSeq(forRowID: $0) }
        historyAnchorOffsetIntoRow = 0
        historyBeginOffsetY = nil
        historyInitialFirstRowID = currentItems.first.flatMap {
            content?.rowIDs(in: $0).first
        }
        historyPageFirstRowID = nil
        let inset = collectionView.adjustedContentInset
        let rawTop = collectionView.contentOffset.y + inset.top
        let contentHeight = max(0, layout.contentHeight)
        // A transient offset can sit outside the content (a height collapse
        // before UIKit clamps). Anchoring from it produces a massive negative
        // offsetIntoRow and later a blank viewport (device report 23:02:
        // off=-57129, into=-57096, contentH=49598). Never derive an anchor
        // from a viewport that is not inside the content.
        let top = min(max(rawTop, 0), contentHeight)
        let requestedAnchor = anchorRowID.flatMap { rowID -> (TimelineListItem, TimelineListLayoutAttributes)? in
            guard let item = content?.item(containingRow: rowID),
                  let attributes = layout.attributes(for: item.itemID) else { return nil }
            return (item, attributes)
        }
        let requestedInto = requestedAnchor.map { top - $0.1.frame.minY }
        func applyAnchor(item: TimelineListItem, rowID: String?,
                         into: CGFloat) {
            historyAnchorItemID = item.itemID
            historyAnchorRowID = rowID ?? content?.rowIDs(in: item).first
            historyAnchorOrderSeq = historyAnchorRowID.flatMap {
                content?.orderSeq(forRowID: $0)
            }
            historyAnchorOffsetIntoRow = into
            historyBeginOffsetY = collectionView.contentOffset.y
            captureHistoryAnchorSuccessor()
            anchorDriver?.beginHistoryPaging(anchorID: item.itemID, offsetIntoRow: into)
            let attributes = layout.attributes(for: item.itemID)
            probeHistory("begin reqRow=\(rowID ?? "-") item=\(item.itemID) "
                + "rowY=\(attributes?.frame.minY ?? -1) into=\(into) "
                + "off=\(collectionView.contentOffset.y) inset=\(inset.top) "
                + "contentH=\(layout.contentHeight) items=\(currentItems.count) "
                + "sanitized=\(abs(rawTop - top) > 1 ? 1 : 0)")
        }
        if let requestedAnchor, let requestedInto,
           abs(rawTop - top) <= 1,
           let attributes = layout.attributes(for: requestedAnchor.0.itemID),
           requestedInto >= -viewport.visibleHeight,
           requestedInto <= attributes.frame.height + viewport.visibleHeight {
            applyAnchor(item: requestedAnchor.0, rowID: anchorRowID,
                        into: restingTopAdjustedInto(itemID: requestedAnchor.0.itemID,
                                                     top: top, into: requestedInto))
        } else if let fallback = anchor(at: top - inset.top),
                  let item = currentItems.first(where: { $0.itemID == fallback.id }) {
            applyAnchor(item: item, rowID: content?.rowIDs(in: item).first,
                        into: restingTopAdjustedInto(itemID: item.itemID, top: top,
                                                     into: fallback.offsetIntoRow))
        } else {
            anchorDriver?.beginHistoryPaging()
            probeHistory("begin unresolved reqRow=\(anchorRowID ?? "-") "
                + "off=\(collectionView.contentOffset.y) contentH=\(layout.contentHeight) "
                + "items=\(currentItems.count) sanitized=\(abs(rawTop - top) > 1 ? 1 : 0)")
        }
        // A page that never changes content would otherwise pin this mode.
        historyPagingTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.historyPaging else { return }
            self.endHistoryPaging()
            self.endHistoryAnchorSettling()
        }
    }

    /// A history page regroups the whole window, so the anchor item's id can
    /// change even though its rows are still present. Rebind the driver to
    /// the item that now contains the reader's row before resolving the
    /// target; keeping the same `offsetIntoRow` preserves the old item top's
    /// screen position.
    private func reanchorHistoryPageIfNeeded() {
        guard historyPaging || historyAnchorSettling,
              let rowID = historyAnchorRowID, let content else { return }
        guard let item = content.item(containingRow: rowID) else {
            // A prepend can regroup the rows and rename or absorb the anchor
            // row. Leaving the stale placement makes `enforceReadingPlacement`
            // resolve nil, so the inserted height is never compensated (b953
            // t=15.49: off -207 -> -113, d=94.3). Rebind to the row under the
            // viewport top — what the reader is actually looking at.
            rebindHistoryAnchor(reason: "lost-row", lostRowID: rowID)
            return
        }
        // The stored offset can itself be garbage when the request started
        // from an out-of-content viewport. Rebinding the row would then
        // enforce a huge negative target and leave no visible cells (device
        // report 23:02: off=-4612, contentH=102992, visible=0). Fall back to
        // the row under the current viewport instead of the lost anchor.
        if let attributes = layout.attributes(for: item.itemID) {
            let bound = max(viewport.visibleHeight, 2_000)
            let into = historyAnchorOffsetIntoRow
            if !into.isFinite || into < -bound || into > attributes.frame.height + bound {
                let rawTop = collectionView.contentOffset.y
                    + collectionView.adjustedContentInset.top
                let top = min(max(rawTop, 0), max(0, layout.contentHeight))
                guard let fallback = anchor(at: top - collectionView.adjustedContentInset.top),
                      let fallbackItem = currentItems.first(where: { $0.itemID == fallback.id }) else {
                    probeHistory("reanchor reset row=\(rowID) no-fallback into=\(into)")
                    return
                }
                let old = historyAnchorItemID ?? "-"
                historyAnchorItemID = fallbackItem.itemID
                historyAnchorRowID = content.rowIDs(in: fallbackItem).first
                historyAnchorOffsetIntoRow = fallback.offsetIntoRow
                anchorDriver?.beginHistoryPaging(anchorID: fallbackItem.itemID,
                                                 offsetIntoRow: fallback.offsetIntoRow)
                probeHistory("reanchor reset row=\(rowID) old=\(old) "
                    + "new=\(fallbackItem.itemID) badInto=\(into) "
                    + "into=\(fallback.offsetIntoRow) contentH=\(layout.contentHeight)")
                return
            }
        }
        guard item.itemID != historyAnchorItemID else { return }
        let old = historyAnchorItemID ?? "-"
        historyAnchorItemID = item.itemID
        anchorDriver?.beginHistoryPaging(anchorID: item.itemID,
                                         offsetIntoRow: historyAnchorOffsetIntoRow)
        probeHistory("reanchor row=\(rowID) old=\(old) new=\(item.itemID) "
            + "into=\(historyAnchorOffsetIntoRow) contentH=\(layout.contentHeight)")
    }

    /// The anchor row left the window (a prepend regrouped or renamed it, or
    /// a trim dropped it). The row id is not durable across a regroup, but the
    /// anchor's `orderSeq` is: rebind to the nearest surviving row at or after
    /// it so the page's inserted height is still compensated. The old code
    /// dropped the placement here, so the shift was never corrected (b953
    /// t=15.49: off -207 -> -113, d=94.3). Last resort: the row under the
    /// viewport top, which at least keeps further corrections anchored.
    private func rebindHistoryAnchor(reason: String, lostRowID: String) {
        guard let content else { return }
        if let successor = historyAnchorSuccessor,
           layout.attributes(for: successor.id) != nil,
           let item = currentItems.first(where: { $0.itemID == successor.id }) {
            let old = historyAnchorItemID ?? "-"
            let into = historyAnchorOffsetIntoRow - successor.delta
            historyAnchorSuccessor = nil
            historyAnchorItemID = item.itemID
            historyAnchorRowID = content.rowIDs(in: item).first
            historyAnchorOrderSeq = historyAnchorRowID.flatMap { content.orderSeq(forRowID: $0) }
            historyAnchorOffsetIntoRow = into
            anchorDriver?.beginHistoryPaging(anchorID: item.itemID, offsetIntoRow: into)
            probeHistory("reanchor successor(\(reason)) row=\(lostRowID) old=\(old) "
                + "new=\(item.itemID) delta=\(successor.delta) into=\(into) "
                + "contentH=\(layout.contentHeight)")
            return
        }
        if let target = historyAnchorOrderSeq,
           let item = nearestAnchorableItem(orderSeqAtLeast: target) {
            let old = historyAnchorItemID ?? "-"
            let into = historyAnchorOffsetIntoRow
            historyAnchorItemID = item.itemID
            historyAnchorRowID = content.rowIDs(in: item).first
            historyAnchorOrderSeq = historyAnchorRowID.flatMap { content.orderSeq(forRowID: $0) }
            anchorDriver?.beginHistoryPaging(anchorID: item.itemID, offsetIntoRow: into)
            probeHistory("reanchor order(\(reason)) row=\(lostRowID) seq=\(target) "
                + "old=\(old) new=\(item.itemID) into=\(into) "
                + "contentH=\(layout.contentHeight)")
            return
        }
        let rawTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let top = min(max(rawTop, 0), max(0, layout.contentHeight))
        guard let fallback = anchor(at: top - collectionView.adjustedContentInset.top),
              let fallbackItem = currentItems.first(where: { $0.itemID == fallback.id }) else {
            probeHistory("reanchor \(reason) row=\(lostRowID) no-fallback")
            return
        }
        let old = historyAnchorItemID ?? "-"
        historyAnchorItemID = fallbackItem.itemID
        historyAnchorRowID = content.rowIDs(in: fallbackItem).first
        historyAnchorOrderSeq = historyAnchorRowID.flatMap { content.orderSeq(forRowID: $0) }
        historyAnchorOffsetIntoRow = fallback.offsetIntoRow
        anchorDriver?.beginHistoryPaging(anchorID: fallbackItem.itemID,
                                         offsetIntoRow: fallback.offsetIntoRow)
        probeHistory("reanchor viewport(\(reason)) row=\(lostRowID) "
            + "seq=\(historyAnchorOrderSeq.map(String.init) ?? "nil") old=\(old) "
            + "new=\(fallbackItem.itemID) into=\(fallback.offsetIntoRow) "
            + "contentH=\(layout.contentHeight)")
    }

    private func captureHistoryAnchorSuccessor() {
        historyAnchorSuccessor = nil
        guard let id = historyAnchorItemID,
              let anchorAttributes = layout.attributes(for: id),
              let index = currentItems.firstIndex(where: { $0.itemID == id }) else { return }
        for next in currentItems[(index + 1)...] where TimelineHistoryAnchorRows.isAnchorable(next) {
            guard let attributes = layout.attributes(for: next.itemID) else { continue }
            historyAnchorSuccessor = (next.itemID, attributes.frame.minY - anchorAttributes.frame.minY)
            return
        }
    }

    /// The first anchorable item holding a row with `orderSeq >= target`.
    private func nearestAnchorableItem(orderSeqAtLeast target: Int) -> TimelineListItem? {
        guard let content else { return nil }
        var best: (item: TimelineListItem, seq: Int)?
        for item in currentItems where TimelineHistoryAnchorRows.isAnchorable(item) {
            for rowID in content.rowIDs(in: item) {
                guard let seq = content.orderSeq(forRowID: rowID) else { continue }
                if seq == target { return item }
                guard seq > target else { continue }
                if best == nil || seq < best!.seq { best = (item, seq) }
            }
        }
        return best?.item
    }

    func endHistoryPaging() {
        historyPagingTimeout?.cancel()
        historyPagingTimeout = nil
        historyPageArriving = false
        historyInitialFirstRowID = nil
        historyPageFirstRowID = nil
        guard historyPaging else { return }
        if let anchorID = historyAnchorItemID,
           let attributes = layout.attributes(for: anchorID) {
            probeHistory("end item=\(anchorID) screenY=\(attributes.frame.minY - collectionView.contentOffset.y) "
                + "off=\(collectionView.contentOffset.y) contentH=\(layout.contentHeight)")
        } else {
            probeHistory("end item=\(historyAnchorItemID ?? "-") gone off=\(collectionView.contentOffset.y) "
                + "contentH=\(layout.contentHeight)")
        }
        anchorDriver?.endHistoryPaging()
        historyPaging = false
        // Keep the row/offset for the settle window; `endHistoryAnchorSettling`
        // clears them. A page's last height corrections land after this call.
        // A page that opens no settle window (no anchor) closes here; one that
        // does closes when the window ends. Deferred one turn: the apply path
        // calls `beginHistoryAnchorSettling` right after this.
        DispatchQueue.main.async { [weak self] in self?.closeHistoryPageCycle() }
    }

    /// A reader resting on the list's top shows the 16 pt inset above the
    /// first row, and the spinner row (0 pt until the request flips it on)
    /// appears above that row. `anchor(at:)` clamps a point above the first
    /// row to `into = 0`, so the paging anchor pinned the row's top to the
    /// viewport top: the inset and the 36 pt spinner both went under the
    /// navigation bar (user 2026-12-03 04:14, b1927). Keep what the reader
    /// sees at the top: the inset as a negative offset, minus the spinner
    /// about to appear.
    private func restingTopAdjustedInto(itemID: String, top: CGFloat,
                                        into: CGFloat) -> CGFloat {
        guard TimelineTopSpinnerPlacement.enabled,
              let first = currentItems.first(where: TimelineHistoryAnchorRows.isAnchorable),
              first.itemID == itemID,
              let attributes = layout.attributes(for: itemID),
              top < attributes.frame.minY else { return into }
        var adjusted = top - attributes.frame.minY
        let spinnerHeight = currentItems.first == .olderPrompt
            ? (layout.attributes(for: TimelineListItem.olderPrompt.itemID)?.frame.height ?? 0)
            : 0
        if spinnerHeight <= 0.5 { adjusted -= Self.olderSpinnerHeight }
        probeHistory("begin restingTop item=\(itemID) into=\(into)->\(adjusted)")
        return adjusted
    }

    /// Keep the reading anchor enforced for a short quiet window after the
    /// page commits. `historyPaging` is already false here (the gate asserts
    /// it), so the driver's own content-change branch no longer runs.
    private func beginHistoryAnchorSettling() {
        guard historyAnchorRowID != nil else { return }
        historyAnchorSettling = true
        historySettleGeneration = readerIntentGeneration
        historySettleAnchorStartY = historyAnchorItemID
            .flatMap { layout.attributes(for: $0)?.frame.minY } ?? .nan
        probeHistory("settle begin row=\(historyAnchorRowID ?? "-") "
            + "into=\(historyAnchorOffsetIntoRow) contentH=\(layout.contentHeight)")
        historySettleTask?.cancel()
        historySettleTask = Task { @MainActor [weak self] in
            // A gesture at the moment of correction owns the viewport; wait
            // for it to finish (bounded) instead of fighting the finger.
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, self.historyAnchorSettling else { return }
                if self.isUserScrolling { continue }
                // The settle window compensates late height changes above the
                // anchor. The reader moving on their own invalidates it, and
                // with no change to the anchor's own frame there is nothing to
                // compensate: re-resolving a stale anchor then pulled the
                // reader from the top back down ~290 pt on every auto page
                // (device report 2026-10-31 03:46, contentH unchanged).
                guard self.readerIntentGeneration == self.historySettleGeneration else {
                    self.endHistoryAnchorSettling()
                    return
                }
                if let startY = self.historyAnchorItemID.flatMap({
                       self.layout.attributes(for: $0)?.frame.minY
                   }),
                   startY.isFinite, self.historySettleAnchorStartY.isFinite,
                   abs(startY - self.historySettleAnchorStartY) <= 0.5 {
                    self.endHistoryAnchorSettling()
                    return
                }
                self.enforceSettledHistoryPlacement()
                self.endHistoryAnchorSettling()
                return
            }
            self?.endHistoryAnchorSettling()
        }
    }

    /// Enforce the page's reading anchor, not the driver's live placement.
    ///
    /// The apply path rebinds through `reanchorHistoryPageIfNeeded()` before
    /// every enforcement; the settle task used to trust the driver state.
    /// Gestures and UIKit scroll events during the request rewrite that state
    /// from the viewport, and at the top edge `anchor(at:)` names the window's
    /// *first* item — after the prepend that item's row is the top of the
    /// newly loaded page. The settle then wrote the apply's own correction
    /// (4160/7048/7125) back to -97, which also re-armed the near-top
    /// auto-load latch and looped (b750 report 2026-10-31 02:24).
    private func enforceSettledHistoryPlacement() {
        guard let itemID = historyAnchorItemID else {
            anchorDriver?.enforceReadingPlacement()
            return
        }
        // The settle correction repairs late height changes at the page's
        // anchor. A reader who has already moved more than a viewport away
        // owns their position; the apply-time correction is the one that
        // lands large drift, never this quiet-window pass.
        if let attributes = layout.attributes(for: itemID) {
            let target = attributes.frame.minY + historyAnchorOffsetIntoRow
                - collectionView.adjustedContentInset.top
            let drift = abs(collectionView.contentOffset.y - target)
            if drift > 0.5 {
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.history.anchor",
                    sessionID: diagnosticSessionID,
                    detail: ["line": "settle-ease item=\(itemID) drift=\(Int(drift)) "
                        + "off=\(Int(collectionView.contentOffset.y)) target=\(Int(target))"],
                    dedupe: false)
            }
            if drift > max(viewport.visibleHeight, 2_000) { return }
        }
        anchorDriver?.beginHistoryPaging(anchorID: itemID,
                                         offsetIntoRow: historyAnchorOffsetIntoRow)
        // Ease, don't place: a late measurement correction can be hundreds of
        // points and must not land as a one-frame jump.
        anchorDriver?.easeSettledHistoryPlacement()
    }

    private func endHistoryAnchorSettling() {
        if historyAnchorSettling {
            probeHistory("settle end off=\(collectionView.contentOffset.y) "
                + "contentH=\(layout.contentHeight)")
        }
        historySettleTask?.cancel()
        historySettleTask = nil
        historyAnchorSettling = false
        historyAnchorItemID = nil
        historyAnchorRowID = nil
        historyAnchorOrderSeq = nil
        historyAnchorOffsetIntoRow = 0
        historyAnchorSuccessor = nil
        rematerializeVisibleBand("historySettle")
        scheduleBlankViewportCheck("historySettle")
        closeHistoryPageCycle()
    }

    /// The adapter's prepend snapshot is the one that carries the page. The
    /// v2 path does not install a one-shot absolute target; the first-row
    /// marker lets an earlier in-flight apply finish without consuming the
    /// page's correction.
    func noteHistoryPageArriving(firstRowID: String?) {
        guard historyPaging else { return }
        historyPageArriving = true
        historyPageFirstRowID = firstRowID
        probeHistory("arriving pageFirst=\(firstRowID ?? "-") "
            + "initialFirst=\(historyInitialFirstRowID ?? "-") "
            + "currentFirst=\(currentItems.first.flatMap { content?.rowIDs(in: $0).first } ?? "-") "
            + "items=\(currentItems.count) contentH=\(layout.contentHeight)")
    }

    /// The near-top band. A reader resting at the bottom keeps the old 320 pt
    /// band: with the 1.5-screen prefetch band any session up to ~2.5 screens
    /// tall would page as soon as it opened, and `loadOlder` takes the reader
    /// off the bottom follow (`disarmBottom`, reading placement) — a streaming
    /// reply would then grow below the screen (adversarial review 2026-12-03).
    private func olderAutoLoadDistance(_ viewport: TimelineViewport) -> CGFloat {
        TimelinePagingPolicy.olderAutoLoadDistance(
            visibleHeight: viewport.visibleHeight,
            readerAtBottom: viewport.measuredAtBottom)
    }

    private func maybeAutoLoadOlder(_ viewport: TimelineViewport) {
        guard viewport.isMeasured else { return }
        // The opening owns the position until it lands at the bottom. A cold
        // open presents an empty/partial window at the top for a few frames;
        // without this gate the near-top trigger fires there, starts a history
        // read and replaces the opening's bottom landing (device report
        // 2026-10-31 03:10: the app opened at the top, paged history, and only
        // reached the newest rows 3.7 s later — "回来在页面中间").
        guard !pagingPolicy.openingBottomPending else { return }
        guard openingPlaced else { return }
        let nearTop = viewport.offsetY + viewport.topInset
            <= olderAutoLoadDistance(viewport)
        guard nearTop else {
            // The viewport moved off the top: the latch re-arms on its own
            // (no intent bump, so a layout change cannot void a bottom
            // return).
            pagingPolicy.noteViewportLeftTop()
            return
        }
        // A list shorter than the viewport is already showing both edges; let
        // the prompt/pull own that case instead of auto-loading every page.
        let contentIsTaller = viewport.contentHeight > viewport.visibleHeight + 1
        guard contentIsTaller else { return }
        guard !navigationSuspended, canLoadOlder else { return }
        if isHistoryPrependActive {
            deferOlderAutoLoad(reason: historyPaging ? "paging"
                : historyAnchorSettling ? "settling" : "insertion")
            return
        }
        if pagingPolicy.topFlyActive {
            // The fly's arrival re-checks once (`endTopFly`); no retry timer.
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
                detail: ["action": "defer", "reason": "fly"])
            return
        }
        guard pagingPolicy.mayAutoLoadOlder(contentIsTallerThanViewport: true) else {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
                detail: ["action": "skip", "reason": "disarmed"])
            return
        }
        pagingPolicy.didAutoLoadOlder()
        olderAutoLoadDeferred = false
        olderAutoLoadRetryTask?.cancel()
        olderAutoLoadRetryTask = nil
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
            detail: ["action": "fire",
                     "top": String(Int((viewport.offsetY + viewport.topInset).rounded())),
                     "contentH": String(Int(viewport.contentHeight.rounded()))],
            dedupe: false)
        probeHistory("auto-older fire top=\(viewport.offsetY + viewport.topInset) "
            + "contentH=\(viewport.contentHeight) visH=\(viewport.visibleHeight)")
        onNeedsOlder?()
    }

    /// Retries a near-top shot that was due while a page still owned the
    /// position. The latch is still armed (it is consumed only on fire), so
    /// the retry fires as soon as the page settles, or ends quietly once the
    /// viewport has left the top band.
    private func deferOlderAutoLoad(reason: String) {
        if !olderAutoLoadDeferred {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
                detail: ["action": "defer", "reason": reason], dedupe: false)
        }
        olderAutoLoadDeferred = true
        olderAutoLoadRetryTask?.cancel()
        olderAutoLoadRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.olderAutoLoadDeferred,
                  self.isViewLoaded else { return }
            self.olderAutoLoadDeferred = false
            self.maybeAutoLoadOlder(self.viewport)
        }
    }

    private func maybeAutoLoadLatest(_ viewport: TimelineViewport) {
        guard viewport.isMeasured else { return }
        if latestAutoLoadNeedsNewBottomVisit {
            // Only a real gesture that leaves the bottom counts as a new
            // visit. A short history page or a content-height change may
            // report "at bottom" without the reader asking for newer rows.
            guard !viewport.measuredAtBottom, isUserScrolling else { return }
            latestAutoLoadNeedsNewBottomVisit = false
            latestAutoLoadSuppressed = false
            latestAutoLoadArmed = true
        }
        guard viewport.measuredAtBottom else {
            // A content-height change can dip the viewport out of bottom
            // without the reader moving. Only a real gesture clears the
            // local-first suppression; otherwise the same read restarts and
            // its spinner never settles.
            if isUserScrolling {
                latestAutoLoadSuppressed = false
                latestAutoLoadArmed = true
            } else if !latestAutoLoadSuppressed {
                latestAutoLoadArmed = true
            }
            return
        }
        guard !navigationSuspended, canLoadLatest, !isHistoryPrependActive,
              latestAutoLoadArmed else { return }
        // Reaching the bottom of a history window is the reader's request for
        // the newest side. One trigger per bottom episode: a failed load waits
        // for a fresh leave-and-return (or the visible latest prompt).
        latestAutoLoadArmed = false
        probeHistory("auto-latest fire off=\(viewport.offsetY) "
            + "contentH=\(viewport.contentHeight) visH=\(viewport.visibleHeight)")
        onNeedsLatest?()
    }

    private func publishScrollDownIndicator() {
        let next = showsScrollDownIndicator
        guard next != lastScrollDownIndicator else { return }
        lastScrollDownIndicator = next
        onScrollDownIndicatorChanged?(next)
    }

    /// Called by `loadLatest()` before its await: the newer window can be
    /// applied before the post-await `requestBottom` runs, so the return
    /// intent must exist first.
    func beginWindowReplacementReturn() {
        // No wall-clock deadline here: this arm exists precisely because the
        // window apply can land at any time during a slow `loadLatest` await.
        // The post-await `requestBottom` re-arms with the bounded lifetime.
        windowReplacementReturn = true
        pagingPolicy.armBottomReturn()
        windowReturnToken &+= 1
    }

    private func armWindowReplacementReturn() {
        windowReplacementReturn = true
        pagingPolicy.armBottomReturn()
        windowReturnToken &+= 1
        let token = windowReturnToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.windowReturnToken == token else { return }
            self.windowReplacementReturn = false
        }
    }

    /// A send pins the page to the bottom until the reader scrolls: working
    /// row → tool row swaps must not leave the page short of the new bottom.
    func beginStickyFollow() {
        anchorDriver?.beginStickyFollow()
    }

    /// One line per second at most. A return request is the only record of
    /// what pulled the page to the bottom when the reader did not: a
    /// `forced=0` request on a reading placement is refused by the gate and
    /// must never move the page, while a `forced=1` one with no tap in sight
    /// is the device report's suspect (pp 2026-11-26: the page flew to the
    /// bottom while the reader had parked 185 pt above it, runtime idle).
    private func noteBottomRequest(animated: Bool, forced: Bool, source: String) {
        let now = CACurrentMediaTime()
        guard now - lastBottomRequestLogAt >= 1 else { return }
        lastBottomRequestLogAt = now
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.bottom.request",
            sessionID: diagnosticSessionID,
            detail: [
                "animated": animated ? "1" : "0",
                "forced": forced ? "1" : "0",
                "placement": anchorDriver?.state.placement == .end ? "end" : "anchor",
                "tracking": collectionView?.isTracking == true ? "1" : "0",
                "decelerating": phase.phase == .decelerating ? "1" : "0",
                "offsetY": String(format: "%.1f", collectionView?.contentOffset.y ?? -1),
                "atBottom": viewport.measuredAtBottom ? "1" : "0",
                "source": source,
            ],
            dedupe: false)
    }

    /// Forced commands (pill / loadLatest / approval dismissed / window
    /// re-assert) arm unconditionally; follow requests use the gated arm.
    func requestBottom(animated: Bool, forced: Bool = true, source: String = "other") {
        noteBottomRequest(animated: animated, forced: forced, source: source)
        if navigationSuspended {
            suspendedBottomRequest = (animated, forced || (suspendedBottomRequest?.forced ?? false),
                                      source, CACurrentMediaTime())
            return
        }
        guard collectionView != nil else { return }
        // An approval card owns the page until it resolves; only a forced
        // command (the card disappearing, load-latest) may override it.
        if interactionPresented && !forced { return }
        // A follow request only follows a page that is waiting at the end;
        // a reader up in history is never pulled by new content.
        if !forced, anchorDriver?.state.placement != .end { return }
        // Official `askedForEnd` is ignored while the finger is on the list;
        // defer it and replay at the gesture end.
        if collectionView.isTracking {
            pendingGestureBottomRequest = (
                animated,
                forced || (pendingGestureBottomRequest?.forced ?? false),
                pagingPolicy.readerIntentGeneration,
                source, CACurrentMediaTime())
            return
        }
        if forced { armWindowReplacementReturn() }
        // A programmatic write interrupts UIKit's deceleration without a
        // guaranteed didEndDecelerating; close the user-scroll phase here so
        // the settle passes and guards do not stay blocked.
        if phase.phase == .decelerating {
            let transition = phase.apply(.didEndDecelerating)
            onPhaseChanged?(transition)
        }
        anchorDriver?.requestEnd(animated: animated
            && !reduceMotion && !UIAccessibility.isVoiceOverRunning)
        // The request moves the placement to `.end` synchronously; hide the
        // return control now instead of waiting for the first offset sample
        // (a request that needs no movement would otherwise leave it up).
        publishScrollDownIndicator()
        scheduleVisibleCellSettle()
    }

    func setReduceMotion(_ value: Bool) {
        reduceMotion = value
    }

    /// Opening: arm the bottom before the first snapshot so every measured
    /// content-size change pins there, then land without an animation. The
    /// wrapper's 400 ms fallback settles the cold-load mask even if the window
    /// never arrives.
    func beginOpeningBottom(resetLanding: Bool = false) {
        if resetLanding { anchorDriver?.resetOpeningArrival() }
        // Hold the near-top trigger until this landing is observed (or the
        // bounded fallback expires): the first frames show an empty window at
        // the top, and paging history there would replace the landing. Held
        // before the suspended/unloaded early returns: b1927's cold opens
        // fired at off=-113 within 70 ms of the first rows and only then
        // landed (inferred: the request had parked behind one of them).
        holdOlderAutoLoadForPlacement()
        if navigationSuspended {
            suspendedOpeningRequest = true
            return
        }
        guard collectionView != nil else { return }
        anchorDriver?.requestEnd(animated: false)
    }

    /// A placement (opening landing or saved-anchor restore) owns the position;
    /// the near-top trigger waits for it, at most 2 s.
    func holdOlderAutoLoadForPlacement() {
        pagingPolicy.beginOpening()
        holdOpeningPlaced()
        openingBottomDeadline?.cancel()
        openingBottomDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.pagingPolicy.openingFallbackExpired()
        }
    }

    /// A restored anchor landed (or was abandoned): the reader is where the
    /// placement put them, so the near-top band may be judged again.
    func releaseOlderAutoLoadHold() {
        openingBottomDeadline?.cancel()
        openingBottomDeadline = nil
        markOpeningPlaced("restore")
        guard pagingPolicy.openingBottomPending else { return }
        pagingPolicy.openingFallbackExpired()
        if isViewLoaded { maybeAutoLoadOlder(viewport) }
    }

    private func holdOpeningPlaced() {
        openingPlaced = false
        openingPlacedDeadline?.cancel()
        openingPlacedDeadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.markOpeningPlaced("timeout")
            if self.isViewLoaded { self.maybeAutoLoadOlder(self.viewport) }
        }
    }

    private func markOpeningPlaced(_ reason: String) {
        guard !openingPlaced else { return }
        openingPlaced = true
        openingPlacedDeadline?.cancel()
        openingPlacedDeadline = nil
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
            detail: ["action": "placed", "reason": reason], dedupe: false)
    }

    /// Opens `openingPlaced` on a measured landing over real content.
    private func noteOpeningPlaced(_ viewport: TimelineViewport) {
        guard !openingPlaced, !historyPaging, !historyAnchorSettling,
              viewport.contentHeight > viewport.visibleHeight + 1,
              viewport.measuredAtBottom else { return }
        markOpeningPlaced("landed")
    }

    /// The opening's bottom landing was observed; the near-top trigger may
    /// page history again.
    ///
    /// "At the bottom" of an empty or sub-viewport window proves nothing: the
    /// first frames of a cold open sit at the bottom of zero content, and
    /// releasing the gate there re-opened the near-top trigger before the real
    /// landing (device report 2026-10-31 03:55: the empty bottom cleared the
    /// gate at t=0.01, the restored window then sat at the top and paged
    /// history at t=0.14, whose prepend jumped the offset +6,530).
    private func noteOpeningBottomSettled(_ viewport: TimelineViewport) {
        guard pagingPolicy.openingBottomPending,
              !historyPaging, !historyAnchorSettling else { return }
        let wasPending = pagingPolicy.openingBottomPending
        pagingPolicy.noteLanding(
            contentIsTallerThanViewport: viewport.contentHeight > viewport.visibleHeight + 1,
            atBottom: viewport.measuredAtBottom)
        guard wasPending, !pagingPolicy.openingBottomPending else { return }
        openingBottomDeadline?.cancel()
        openingBottomDeadline = nil
    }

    /// The opening's arrival check. `onApplyCompleted` can run before the
    /// collection view has laid out the first snapshot (the C3 gate itself
    /// calls `layoutIfNeeded` there), so force the pass, land, and report
    /// whether the measured viewport is truly at the bottom. The caller keeps
    /// the cold-load mask until this returns true, or its 400 ms fallback.
    @discardableResult
    func settleOpeningBottom() -> Bool {
        guard let collectionView, !navigationSuspended else { return false }
        collectionView.layoutIfNeeded()
        beginOpeningBottom()
        return viewport.isMeasured && viewport.contentHeight > 0 && viewport.measuredAtBottom
    }

    /// Follow requests keep the official semantics: askedForEnd only acts
    /// from a following page (the reducer ignores it while dragging).
    @discardableResult
    func requestFollowingBottom(requiresNoInteraction: Bool) -> Bool {
        guard !navigationSuspended else { return false }
        if requiresNoInteraction && interactionPresented { return false }
        guard anchorDriver?.state.placement == .end else { return false }
        anchorDriver?.requestEnd(animated: true)
        return true
    }

    /// Compatibility seam for the C3 gate (C5 rewrites its assertions against
    /// the placement state); the anchor model has no separate arm.
    @discardableResult
    func armFollowingBottom(readerRestsAtBottom: Bool, mode: TimelineScrollState.Mode,
                            interactionPresented: Bool, requiresNoInteraction: Bool) -> Bool {
        _ = readerRestsAtBottom; _ = mode
        _ = interactionPresented; _ = requiresNoInteraction
        return true
    }

    func disarmBottom() {
        anchorDriver?.adoptReadingPlacement()
        // The placement (not the offset) moved; re-evaluate the control so a
        // reader takeover can reveal it without waiting for the next sample.
        publishScrollDownIndicator()
    }

    func readerDidRestAtBottom(_ rests: Bool, interactionPresented: Bool) {
        _ = rests; _ = interactionPresented
    }

    /// An approval appearing stops automatic following; its disappearance is
    /// an explicit return (the old `setInteractionPresented`).
    func setInteractionPresented(_ presented: Bool) {
        guard interactionPresented != presented else { return }
        interactionPresented = presented
        anchorDriver?.interactionPresentedChanged(presented)
    }

    /// Stops the in-flight programmatic return. The old view released its
    /// `ScrollPosition` target on the same edges (approval appears, drawer
    /// moves); leaving the motion running would still pull the page.
    private func stopBottomAnimation() {
        anchorDriver?.haltMotion()
        if phase.phase == .animating {
            let transition = phase.apply(.watchdogExpired)
            onPhaseChanged?(transition)
        }
    }

    // MARK: - Container anchoring

    /// The old timeline's `.defaultScrollAnchor(.bottom, for: .sizeChanges)`:
    /// a container height change (split view, rotation) keeps the newest row at
    /// the input bar. Content-size changes are not anchored here; those follow
    /// only while the bottom target is armed.
    ///
    /// Inset-only changes (keyboard, composer height) do not come through
    /// here: the anchor driver writes them inside the safe-area update's
    /// animation transaction and follows only a waiting-at-end placement.
    private func handleContainerHeightChange() {
        guard let collectionView else { return }
        let height = collectionView.bounds.height
        let heightChanged = lastContainerHeight > 0 && abs(height - lastContainerHeight) > 0.5
        lastContainerHeight = height
        guard heightChanged, !navigationSuspended, !phase.userIsScrolling else { return }
        anchorDriver?.containerChanged()
    }

    private func beginPulls(at viewport: TimelineViewport) {
        // The prompt flags are geometric, not model flags: a pull anywhere
        // else in the transcript must not be read as "at history edge".
        olderPromptVisible = currentItems.first == .olderPrompt && canLoadOlder
            && promptIsVisible(.olderPrompt)
        latestPromptVisible = currentItems.last == .latestPrompt && canLoadLatest
            && promptIsVisible(.latestPrompt)
        olderPull.begin(at: viewport, promptVisible: olderPromptVisible, canLoad: canLoadOlder)
        latestPull.begin(at: viewport, promptVisible: latestPromptVisible, canLoad: canLoadLatest)
    }

    /// A drag can start just below the top and reach the prompt mid-gesture.
    /// The one-time arm at `scrollViewWillBeginDragging` would miss it, which
    /// is exactly the "pull does nothing, tap works" shape.
    private func rearmVisiblePulls(at viewport: TimelineViewport) {
        if !olderPromptVisible, currentItems.first == .olderPrompt,
           canLoadOlder, promptIsVisible(.olderPrompt) {
            olderPromptVisible = true
            olderPull.begin(at: viewport, promptVisible: true, canLoad: true)
        }
        if !latestPromptVisible, currentItems.last == .latestPrompt,
           canLoadLatest, promptIsVisible(.latestPrompt) {
            latestPromptVisible = true
            latestPull.begin(at: viewport, promptVisible: true, canLoad: true)
        }
    }

    private func promptIsVisible(_ item: TimelineListItem) -> Bool {
        guard let attributes = layout.attributes(for: item.itemID) else { return false }
        let current = viewport
        return attributes.frame.maxY > current.offsetY + current.topInset
            && attributes.frame.minY < current.visibleBottom
    }

    /// The first row at or below the viewport top. A history prepend anchors
    /// to this row so the text the reader is looking at stays put.
    func visibleAnchorRowID() -> String? {
        guard let content else { return nil }
        let top = viewport.offsetY + viewport.topInset
        for item in currentItems {
            guard let attributes = layout.attributes(for: item.itemID) else { continue }
            if attributes.frame.maxY > top {
                return content.rowIDs(in: item).first
            }
        }
        return currentItems.first.flatMap { content.rowIDs(in: $0).first }
    }

    /// The reading anchor in itemID space: the row under the viewport top and
    /// the distance into it (official `readerBeganDragging` derivation).
    /// Static chrome (the older/latest prompts and the tail) is not content:
    /// anchoring on the older prompt makes a prepend insert rows *below* the
    /// anchor, so the prompt stays put and the reader is left looking at the
    /// new page's top. Skip it exactly as the official row list would.
    func anchor(at offset: CGFloat) -> (id: String, offsetIntoRow: CGFloat)? {
        let top = offset + viewport.topInset
        for item in currentItems where TimelineHistoryAnchorRows.isAnchorable(item) {
            guard let attributes = layout.attributes(for: item.itemID) else { continue }
            if attributes.frame.maxY > top {
                return (item.itemID, top - attributes.frame.minY)
            }
        }
        let anchorable = currentItems.filter(TimelineHistoryAnchorRows.isAnchorable)
        guard let first = anchorable.first else { return nil }
        let firstStart = layout.attributes(for: first.itemID)?.frame.minY ?? top
        if top <= firstStart {
            return (first.itemID, max(0, top - firstStart))
        }
        guard let last = anchorable.last,
              let lastAttributes = layout.attributes(for: last.itemID) else {
            return (first.itemID, max(0, top - firstStart))
        }
        return (last.itemID, top - lastAttributes.frame.minY)
    }

    var firstVisibleRowID: String? {
        visibleAnchorRowID()
    }

    private func updatePulls(_ viewport: TimelineViewport) {
        olderPull.update(viewport)
        latestPull.update(viewport)
    }

    private func settlePulls() {
        let older = olderPull.end()
        let latest = latestPull.end()
        if older { onLoadOlder?() }
        else if latest { onLoadLatest?() }
    }

    // MARK: - History anchors and prepend

    func historyLayout(anchorRowID: String, edge: TimelineHistoryLayout.Edge) -> TimelineHistoryLayout? {
        guard let content, let item = content.item(containingRow: anchorRowID),
              let attributes = layout.attributes(for: item.itemID),
              let first = currentItems.first else { return nil }
        let firstRowID = content.rowIDs(in: first).first ?? first.itemID
        return TimelineHistoryLayout(firstRowID: firstRowID, anchorRowID: anchorRowID,
            edge: edge, y: edge == .top ? attributes.frame.minY : attributes.frame.maxY)
    }

    /// The part of a prepended list the anchor projection actually reads:
    /// everything from the new top through the anchor item. Everything below
    /// keeps the height it had in the old window.
    private func measurePrefix(upTo anchorRowID: String,
                               in items: [TimelineListItem]) -> [TimelineListItem] {
        guard let content,
              let index = items.firstIndex(where: {
                  content.anchorRowIDs(in: $0).contains(anchorRowID)
              }) else { return items }
        return Array(items.prefix(index + 1))
    }

    /// The content height `prepare()` will produce for `items`, computed with
    /// the same resolver and spacing the layout uses. A window replacement
    /// consults it before the snapshot applies so the old offset can be moved
    /// inside the replacement's range while every row is still on screen.
    private func projectedContentHeight(items: [TimelineListItem]) -> CGFloat {
        guard let content, columnWidth > 0 else { return layout.contentHeight }
        var y = TimelineListMetrics.topInset
        for (index, item) in items.enumerated() {
            let key = content.heightKey(for: item, width: columnWidth)
            y += layout.heights.resolvedHeight(
                for: key, itemID: item.itemID,
                fallback: content.estimateKind(for: item))
            if index < items.count - 1 {
                y += content.itemSpacing(after: item)
            }
        }
        return y
    }

    /// Where the anchor will sit after `items` is laid out, using the cache's
    /// current heights. The new page was measured synchronously just before
    /// this call, so the value is the same one the post-apply layout produces.
    func projectedHistoryLayout(items: [TimelineListItem], anchorRowID: String,
                                edge: TimelineHistoryLayout.Edge) -> TimelineHistoryLayout? {
        guard let content, columnWidth > 0 else { return nil }
        var y = TimelineListMetrics.topInset
        var firstRowID: String?
        for (index, item) in items.enumerated() {
            let key = content.heightKey(for: item, width: columnWidth)
            // Use the same resolver the layout's `prepare` will use. A
            // re-keyed row keeps the height the reader sees until its cell
            // reports the new one; the prepend target must be computed from
            // that same value or the anchor would move twice (once by the
            // target, once by the report's compensation).
            let height = layout.heights.resolvedHeight(for: key, itemID: item.itemID,
                fallback: content.estimateKind(for: item))
            if index == 0 { firstRowID = content.rowIDs(in: item).first ?? item.itemID }
            if content.anchorRowIDs(in: item).contains(anchorRowID) {
                return TimelineHistoryLayout(firstRowID: firstRowID ?? item.itemID,
                    anchorRowID: anchorRowID, edge: edge,
                    y: edge == .top ? y : y + height)
            }
            y += height
            if index < items.count - 1 {
                y += content.itemSpacing(after: item)
            }
        }
        return nil
    }

    /// Sets the absolute prepend target before the snapshot applies. Returns
    /// the existing `TimelineHistoryPosition` so the caller can feed
    /// `receivedPage`/readiness without re-deriving the origin.
    func beginHistoryRequest(generation: Int, anchorRowID: String,
                             edge: TimelineHistoryLayout.Edge,
                             newItems: [TimelineListItem]) -> TimelineHistoryPosition? {
        guard let origin = historyLayout(anchorRowID: anchorRowID, edge: edge) else { return nil }
        return beginHistoryRequest(generation: generation, anchorRowID: anchorRowID,
            edge: edge, newItems: newItems, origin: origin)
    }

    /// The adapter captures `origin` before it rebuilds its groups. A history
    /// page can merge the anchor's group; after the merge, the old row no
    /// longer resolves to an item that still has layout attributes, so the
    /// origin must be taken from the pre-refresh maps.
    func beginHistoryRequest(generation: Int, anchorRowID: String,
                             edge: TimelineHistoryLayout.Edge,
                             newItems: [TimelineListItem],
                             origin: TimelineHistoryLayout) -> TimelineHistoryPosition? {
        if historyPaging {
            // Official-style path: the anchor driver already holds the
            // reading placement and resolves the new offset from the updated
            // layout. No projected one-shot target is installed.
            probeHistory("request v2 anchor=\(anchorRowID) n=\(newItems.count) "
                + "first=\(newItems.first.flatMap { content?.rowIDs(in: $0).first } ?? "-")")
            noteHistoryPageArriving(firstRowID: newItems.first.flatMap {
                content?.rowIDs(in: $0).first
            })
            return nil
        }
        // Loading older is a browsing action. Stop any programmatic motion;
        // the reading placement then absorbs the prepend by construction.
        stopBottomAnimation()
        // The projected anchor only needs the heights from the new top down
        // to the anchor. Measuring the entire window here made a 300-row
        // history page a synchronous offscreen-hosting pass over every row
        // below it as well (device report 2026-10-30: loading history dropped
        // frames). Rows below the anchor already have heights from the
        // previous window; the post-apply measurement still covers any gap.
        measureSynchronously(measurePrefix(upTo: anchorRowID, in: newItems),
                             width: columnWidth)
        guard let projected = projectedHistoryLayout(items: newItems,
                                                     anchorRowID: anchorRowID, edge: edge) else { return nil }
        let position = TimelineHistoryPosition(id: generation, layout: origin,
            offsetY: collectionView.contentOffset.y, topInset: collectionView.adjustedContentInset.top)
        layout.beginInsertionOwed(generation: generation, origin: origin,
            offsetY: collectionView.contentOffset.y, topInset: collectionView.adjustedContentInset.top)
        layout.updateInsertionOwed(layout: projected)
        insertionProjection = (anchorRowID, edge)
        return position
    }

    func cancelHistoryRequest() {
        insertionProjection = nil
        layout.cancelInsertionOwed()
        endHistoryPaging()
        endHistoryAnchorSettling()
    }

    var items: [TimelineListItem] { currentItems }

    func indexPath(for item: TimelineListItem) -> IndexPath? {
        guard let index = currentItems.firstIndex(of: item) else { return nil }
        return IndexPath(item: index, section: 0)
    }

    /// The item's top edge in screen coordinates.
    func screenY(for item: TimelineListItem) -> CGFloat? {
        guard let attributes = layout.attributes(for: item.itemID) else { return nil }
        return attributes.frame.minY - collectionView.contentOffset.y
    }

    // MARK: - Navigation suspension

    /// The tab page went off screen (or came back). While hidden, snapshot
    /// applies and reloads park; the view keeps ingesting data and the adapter
    /// keeps its latest generation, so the return only needs one apply.
    ///
    /// Only a page that has already applied a snapshot may park: an opening
    /// page must land its first content even if the reader leaves immediately
    /// (a parked first apply is the white-page regression `f5da4f032`).
    func setPageHidden(_ hidden: Bool) {
        guard pageHidden != hidden else { return }
        pageHidden = hidden
        hiddenFlushWatchdog?.cancel()
        hiddenFlushWatchdog = nil
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.page.hidden",
            sessionID: diagnosticSessionID,
            detail: ["hidden": hidden ? "1" : "0",
                     "parked": (pageHidden && hasAppliedSnapshot) ? "1" : "0",
                     "pending": pendingApply == nil ? "0" : "1",
                     "deferredReload": reloadDeferred ? "1" : "0"])
        guard !hidden else { return }
        // b1926: a page coming back on screen owns its bar's edge effect again.
        registerTopEdgeScrollView(force: true)
        // Returning: `shellTabTransitioning` still parks through
        // `navigationSuspended` and its settle edge flushes. This watchdog
        // bounds a missed edge at 0.5 s. The parked work is one coalesced
        // generation (the adapter refreshes to its latest content), so there
        // is no per-frame stream to split by budget.
        let requestedAt = CACurrentMediaTime()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.pageHidden else { return }
            self.hiddenFlushWatchdog = nil
            guard self.pendingApply != nil || self.reloadDeferred else { return }
            let began = CACurrentMediaTime()
            self.applyPendingIfNeeded()
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.page.flush",
                sessionID: self.diagnosticSessionID,
                detail: ["waitedMs": String(Int(((began - requestedAt) * 1000).rounded())),
                         "flushMs": String(Int(((CACurrentMediaTime() - began) * 1000).rounded())),
                         "parked": self.appliesParked ? "1" : "0",
                         "items": String(self.currentItems.count)])
        }
        hiddenFlushWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func setNavigationSuspended(_ suspended: Bool) {
        guard navigationSuspended != suspended else { return }
        navigationSuspended = suspended
        anchorDriver?.navigationSuspendedChanged(suspended)
        if suspended {
            layout.cancelBrowsingCorrections()
            olderPull.cancel()
            latestPull.cancel()
            pendingMeasurementTask?.cancel()
            stopBottomAnimation()
            pendingGestureBottomRequest = nil
        } else {
            // An interrupted animation has no completion; clear the phase so
            // the next reader gesture is not read as an animation completion.
            if phase.phase == .animating {
                let transition = phase.apply(.watchdogExpired)
                onPhaseChanged?(transition)
            }
            // Land parked content before the driver places the viewport
            // against the new heights, in one write rather than a follow.
            // b1926: geometry reports parked during the suspension land in
            // the same write as the parked window.
            let landsParkedReports = TimelineSuspendedHeightLanding.enabled
                && !pendingHostedReports.isEmpty
            firstPaintUnderTransition = false
            if let driver = anchorDriver, collectionView != nil {
                driver.landContentInstantly {
                    applyPendingIfNeeded()
                    if landsParkedReports { applyPendingHostedReports() }
                    collectionView.layoutIfNeeded()
                }
            } else {
                applyPendingIfNeeded()
                if landsParkedReports { applyPendingHostedReports() }
            }
            // The driver's navigationSuspendedChanged(false) performs the
            // placement itself.
            publishViewport()
            scheduleBlankViewportCheck("resume")
            if suspendedOpeningRequest {
                suspendedOpeningRequest = false
                suspendedBottomRequest = nil
                beginOpeningBottom()
            } else if let request = suspendedBottomRequest {
                suspendedBottomRequest = nil
                // Transition-parked requests expire: a send or latest-page
                // return that waited out a switch must not fire seconds
                // later and yank the page (b1675 log: three forced returns
                // with no tap, 6–18 s apart).
                if CACurrentMediaTime() - request.at <= 0.75 {
                    requestBottom(animated: request.animated, forced: request.forced,
                                  source: request.source + "/replay")
                }
            }
        }
        // Suspension hides the return control without a viewport change;
        // resume re-measures through `publishViewport`, and the dedupe keeps
        // this second call free.
        publishScrollDownIndicator()
    }

    /// Where the pending row's bubble will rest once the send's bottom follow
    /// finishes. The send appends the pending bubble and the working row, and
    /// the list follows to the new bottom; while that follow is still
    /// animating, the bubble's reported frame is an intermediate position
    /// (log 2026-11-29: 694 → 603). The final frame comes from the row's
    /// layout frame under the `.end` placement's target offset, so the send
    /// flight can launch at the tap instead of waiting out the keyboard.
    ///
    /// Only the bubble's vertical position is taken from the layout: its x
    /// and size stay the reported ones (the row's frame spans the page, the
    /// bubble is right-aligned inside it). Text-only sends put the bubble at
    /// the row's top + `rowMarginTop`; attachment sends never fly.
    func sendFlightFinalWindowFrame(forItemID id: String, liveFrame: CGRect) -> CGRect? {
        guard let driver = anchorDriver,
              let target = driver.endTargetOffset,
              let attributes = layout.attributes(for: id),
              let view = collectionView else { return nil }
        // A scroll view's coordinate system is its content space: `convert`
        // maps a content point to the window at the *current* offset. Add that
        // offset back and subtract the `.end` target to get the same point's
        // window position after the follow:
        //   window(p, target) = convert(p, current) + current − target.
        // (b1773 subtracted the offset twice; b1774 used `convert(.zero)`,
        // which is content (0,0), not the viewport — both landed at y ≈ −61k.)
        let bubbleContent = CGPoint(
            x: attributes.frame.minX,
            y: attributes.frame.minY + CodePageTheme.rowMarginTop)
        let atCurrentOffset = view.convert(bubbleContent, to: nil)
        let finalTop = atCurrentOffset.y + view.contentOffset.y - target
        return CGRect(origin: CGPoint(x: liveFrame.minX, y: finalTop),
                      size: liveFrame.size)
    }
}

extension TimelineCollectionController: TimelineListLayoutHost {
    var layoutItemCount: Int { currentItems.count }

    func layoutItem(at index: Int) -> TimelineListItem { currentItems[index] }

    var layoutFirstRowID: String? {
        currentItems.first.flatMap { content?.rowIDs(in: $0).first }
    }

    func layoutHeightKey(for item: TimelineListItem, width: CGFloat) -> TimelineHeightKey {
        content?.heightKey(for: item, width: width) ?? TimelineHeightKey(itemID: item.itemID,
            contentRevision: 0, width: width, dynamicType: "", typographyRevision: 0, layoutDirection: 0)
    }

    func layoutEstimateKind(for item: TimelineListItem) -> TimelineHeightEstimateKind {
        content?.estimateKind(for: item) ?? .row
    }

    func layoutFixedHeight(for item: TimelineListItem) -> CGFloat? {
        content?.layoutFixedHeight(for: item)
    }

    func layoutHeightPolicy(for item: TimelineListItem) -> TimelineRowHeightPolicy {
        content?.heightPolicy(for: item) ?? .measured
    }

    func layoutItemSpacing(after item: TimelineListItem) -> CGFloat {
        content?.itemSpacing(after: item) ?? TimelineListMetrics.itemSpacing
    }

    func layoutContentKind(for item: TimelineListItem) -> TimelineMeasurementContent {
        content?.measurementContent(for: item) ?? .markdown
    }

    func layoutInteractionState() -> TimelineLayoutInteractionState {
        var state = content?.interactionState() ?? TimelineLayoutInteractionState()
        let driverFollowing = anchorDriver?.state.placement == .end
        state.hasArmedBottomTarget = driverFollowing
        // Native drags report `.interacting`; the decision's "tracking" input
        // means "the finger is down", so map the native phase onto it. Without
        // this, a pending-measurement correction moves the offset under the
        // reader's finger during a drag.
        state.isTracking = phase.phase == .interacting
        state.isDecelerating = phase.phase == .decelerating
        state.userIsScrolling = phase.userIsScrolling
#if DEBUG
        // Simulator gates drive the drag invariants without a real finger.
        // The override must reach every decision helper, not just the
        // controller's own guards, so apply it here where the layout reads the
        // interaction state.
        if let testGestureState {
            state.isTracking = testGestureState.tracking
            state.isDecelerating = testGestureState.decelerating
            state.userIsScrolling = testGestureState.tracking || testGestureState.decelerating
        }
#endif
        state.interactionPresented = interactionPresented
        state.mode = driverFollowing ? .following : .reading
        state.suppressContentOffsetAdjustment = navigationSuspended
        state.isExplicitFly = anchorDriver?.state.motion == .flying
        return state
    }

#if DEBUG
    func setTestGestureState(tracking: Bool, decelerating: Bool) {
        let previous = testGestureState
        let wasScrolling = previous.map { $0.tracking || $0.decelerating } ?? false
        testGestureState = (tracking: tracking, decelerating: decelerating)
        if tracking || decelerating {
            guard !wasScrolling else { return }
            // The simulator cannot synthesize touches, so the seam must move
            // the same state `scrollViewWillBeginDragging` moves. Without
            // `mode = .reading` a content change under the test finger let
            // `noteBottomArrival` re-arm the bottom target on every frame;
            // the repin then dragged the offset down with the growing row
            // (gate: target moved 388 pt off the screen).
            anchorDriver?.readerBeganDragging()
            windowReplacementReturn = false
            _ = phase.apply(.willBeginDragging)
            layout.noteDragWillBegin()
            return
        }
        guard wasScrolling else {
            // A release without an active test gesture still starts the
            // settle passes; the cell that changed while it ran needs one.
            scheduleVisibleCellSettle()
            return
        }
        // Mirror the matching end callback so the phase machine and the
        // settle passes see a finished drag, exactly like a real scroll end.
        let decelerated = previous?.decelerating == true
        _ = phase.apply(.didEndDragging(willDecelerate: decelerated))
        anchorDriver?.readerLifted(willCoast: decelerated)
        layout.noteDragDidEnd(willDecelerate: decelerated)
        if decelerated {
            _ = phase.apply(.didEndDecelerating)
            anchorDriver?.coastingEnded()
            layout.noteDecelerationDidEnd()
        }
        scheduleVisibleCellSettle()
        scheduleVisibleCellFrameSync()
        schedulePendingMeasurements()
        publishViewport()
    }
#endif

    /// One definition for every guard that must not mutate geometry under the
    /// reader's finger. Release builds read the real collection view.
    var isUserScrolling: Bool {
#if DEBUG
        if let testGestureState {
            return testGestureState.tracking || testGestureState.decelerating
        }
#endif
        return collectionView?.isTracking == true || collectionView?.isDecelerating == true
    }

    func layoutDidSettlePull() { settlePulls() }

    func layoutDidChangeContentHeight(_ height: CGFloat) {
        publishViewport()
        if !didStartAnchorDriver {
            startAnchorDriverIfNeeded()
        } else {
            if historyPaging || historyAnchorSettling {
                reanchorHistoryPageIfNeeded()
            }
            anchorDriver?.contentChanged()
            if historyAnchorSettling, !historyPaging {
                anchorDriver?.enforceReadingPlacement()
            }
        }
        onContentHeightChanged?(height)
    }

    /// The first layout with content flips `hasLanded` and places once. It can
    /// arrive from the controller's own layout pass or from the layout's first
    /// height commit; both must be able to land it.
    private func startAnchorDriverIfNeeded() {
        guard !didStartAnchorDriver, layout.contentHeight > 0,
              !currentItems.isEmpty else { return }
        didStartAnchorDriver = true
        anchorDriver?.viewportChanged()
    }

    /// A width change (rotation, split view) re-keyed rows without an apply.
    /// Measure on the next turn: `prepare` must not start measurement, and
    /// the pending set is only complete after this prepare returns.
    func layoutNeedsMeasurement(width: CGFloat) {
        guard width > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.navigationSuspended, !self.currentItems.isEmpty else { return }
            self.schedulePendingMeasurements()
        }
    }
}

extension TimelineCollectionController: TimelineListLayoutCellReportedHeightHost {
    /// Rows that follow the official hosted-cell contract. The layout needs
    /// this to skip them in the legacy correction paths (streaming-height
    /// cleanup) and to run the hosted height accounting.
    func layoutUsesCellReportedHeight(for item: TimelineListItem) -> Bool {
        content?.usesCellReportedHeight(for: item) ?? false
    }
}


extension TimelineCollectionController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView,
                        willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        // A newly materialized row is the first moment its real SwiftUI
        // content exists. Defer the first fit to the next turn so the hosting
        // view has run its initial layout; the settle passes then wait for an
        // async Markdown parse.
        if currentItems.indices.contains(indexPath.item) {
            // From here on this row's displayed height is a height the reader
            // actually saw; a future re-key may keep it.
            layout.heights.markEverDisplayed(currentItems[indexPath.item].itemID)
        }
        guard !navigationSuspended else { return }
        // Coalesce the burst of willDisplay calls a scroll produces. The
        // scroll-end callbacks start their own settle, so a fast fling does
        // not run a SwiftUI fitting pass per materialized cell.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.navigationSuspended else { return }
            self.scheduleVisibleCellSettle()
        }
    }

    /// A streaming row that scrolls away stops driving per-frame heights (its
    /// display link is reset with the reused cell). Drop its display override
    /// so the offscreen row returns to its measured height; a later
    /// configuration re-installs the current clamp.
    func collectionView(_ collectionView: UICollectionView,
                        didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard currentItems.indices.contains(indexPath.item) else { return }
        layout.clearStreamingHeight(for: currentItems[indexPath.item].itemID)
        scheduleVisibleCellFrameSync()
    }

    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        guard !navigationSuspended else { return }
        // This is the pass where UIKit installs the scroll view's own safe
        // area: install the deferred page inset first, then let the driver
        // recompute (it subtracts that safe area — counting it twice is the
        // new-session 2026-10-28 bug). Our own writes land here too and are
        // no-ops (the value already matches).
        applySafeAreaInsetsIfMounted()
        anchorDriver?.containerInsetsChanged()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard !navigationSuspended else { return }
        logScrollToTopRivalsIfChanged(scrollView)
        // Every build (tab-shell A/B, 2026-12-01): the frame window is a
        // display link plus counters; the stack sampler inside it stays
        // probe-only (`TabSwitchProbe` guards it).
        TabSwitchProbe.shared.beginScroll(tab: "timeline")
        // The reader's finger owns the position, even mid-opening. Each new
        // gesture restores one shot of the near-top trigger and counts as a
        // reader-intent change; the policy owns both so deleting either guard
        // turns a `TimelinePagingPolicyTests` case red.
        pagingPolicy.readerMoved()
        openingBottomDeadline?.cancel()
        openingBottomDeadline = nil
        // A finger on the empty placeholder window proves nothing about
        // where the reader will be once the page lands.
        if viewport.isMeasured, viewport.contentHeight > viewport.visibleHeight + 1 {
            markOpeningPlaced("drag")
        }
        if historyAnchorSettling { endHistoryAnchorSettling() }
        // A real gesture is the reader's intent; it may retry a latest read
        // that a local-first page suppressed.
        latestAutoLoadSuppressed = false
        anchorDriver?.readerBeganDragging()
        // The reader's finger always wins over a window replacement whose
        // return has not resolved yet.
        windowReplacementReturn = false
        let transition = phase.apply(.willBeginDragging)
        onPhaseChanged?(transition)
        layout.noteDragWillBegin()
        beginPulls(at: viewport)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        lastScrollMovementAt = CACurrentMediaTime()
        guard !navigationSuspended else { return }
        noteBlankCoverage()
#if DEBUG
        if testGestureState != nil {
            let y = scrollView.contentOffset.y
            if let last = debugScrollLastOffset, abs(y - last) > 0.5,
               debugScrollCallSites.count < 6 {
                let frames = Thread.callStackSymbols.prefix(14)
                    .map { $0.replacingOccurrences(of: "0x", with: "") }
                    .joined(separator: " | ")
                debugScrollCallSites.append("\(last)->\(y): \(frames)")
            }
            debugScrollLastOffset = y
        }
#endif
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.scrollTick()
        let probeStart = CACurrentMediaTime()
        TimelineProbeStore.shared.enterSection("didScroll")
        defer { TimelineProbeStore.shared.leaveSection() }
#endif
        let current = viewport
        if phase.phase == .interacting { rearmVisiblePulls(at: current) }
        if phase.phase == .interacting || phase.phase == .decelerating { updatePulls(current) }
#if AA_TIMELINE_PROBE
        let probePublish = CACurrentMediaTime()
#endif
        publishViewport()
        // Parked first measurements (rows above the viewport that have never
        // been on screen) come back as soon as their row approaches the
        // viewport, so the reader never sees a parked height.
        layout.promoteDeferredHeightsNearViewport()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("didScroll.publish", since: probePublish)
        let probeAnchor = CACurrentMediaTime()
#endif
        anchorDriver?.scrolledWithoutAHand()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("didScroll.anchor", since: probeAnchor)
        TimelineProbeStore.shared.noteScrollSegment("didScroll.total", since: probeStart)
#endif
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { applyPendingIfNeeded() }
        guard !navigationSuspended else { return }
#if AA_TIMELINE_PROBE
        let probeStart = CACurrentMediaTime()
        TimelineProbeStore.shared.enterSection("endDragging")
        defer {
            TimelineProbeStore.shared.noteScrollSegment("endDragging.total", since: probeStart)
            TimelineProbeStore.shared.leaveSection()
        }
#endif
        // Official: the drag-end event applies only while `motion == dragging`
        // (part-ag §1.7). If a programmatic return is already animating (a
        // product event started it under the finger is deferred, see
        // `requestBottom`), leaving `.animating` alone is what keeps the
        // spring alive.
        if phase.phase == .interacting {
            let transition = phase.apply(.didEndDragging(willDecelerate: decelerate))
            onPhaseChanged?(transition)
            if anchorDriver?.state.motion == .dragging {
                anchorDriver?.readerLifted(willCoast: decelerate)
            }
        }
#if AA_TIMELINE_PROBE
        let probeLayout = CACurrentMediaTime()
#endif
        layout.noteDragDidEnd(willDecelerate: decelerate)
        if !decelerate { layout.flushDeferredHeights() }
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDragging.layout", since: probeLayout)
        let probeSchedule = CACurrentMediaTime()
#endif
        scheduleVisibleCellSettle()
        scheduleVisibleCellFrameSync()
        schedulePendingMeasurements()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDragging.schedule", since: probeSchedule)
        let probePublish = CACurrentMediaTime()
#endif
        publishViewport()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDragging.publish", since: probePublish)
#endif
        replayPendingGestureBottomRequest()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        applyPendingIfNeeded()
        guard !navigationSuspended else { return }
        scheduleBlankViewportCheck("endDecel")
#if AA_TIMELINE_PROBE
        let probeStart = CACurrentMediaTime()
        TimelineProbeStore.shared.enterSection("endDecel")
        defer {
            TimelineProbeStore.shared.noteScrollSegment("endDecel.total", since: probeStart)
            TimelineProbeStore.shared.leaveSection()
        }
#endif
        // Official: the deceleration-end event applies only while
        // `motion == coasting` (part-ag §1.7). A return that halted the coast
        // is `.animating` now; this callback must not set it idle or the
        // follower would stop mid-flight without an arrival.
        if phase.phase == .decelerating {
            let transition = phase.apply(.didEndDecelerating)
            onPhaseChanged?(transition)
            // A return started mid-coast owns the placement now; the native
            // deceleration callback must not re-derive it from a mid-flight
            // position (the reducer guard is motion == .coasting).
            if anchorDriver?.state.motion == .coasting {
                anchorDriver?.coastingEnded()
            }
        }
#if AA_TIMELINE_PROBE
        let probeLayout = CACurrentMediaTime()
#endif
        layout.noteDecelerationDidEnd()
        layout.flushDeferredHeights()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDecel.layout", since: probeLayout)
        let probeSchedule = CACurrentMediaTime()
#endif
        scheduleVisibleCellSettle()
        scheduleVisibleCellFrameSync()
        schedulePendingMeasurements()
        scheduleVisibleCellSettle()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDecel.schedule", since: probeSchedule)
        let probePublish = CACurrentMediaTime()
#endif
        publishViewport()
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteScrollSegment("endDecel.publish", since: probePublish)
#endif
        replayPendingGestureBottomRequest()
    }

    /// See `scrollToTopRivalSignature` in the class body for why this probe
    /// exists and how often it may write a line.
    private func logScrollToTopRivalsIfChanged(_ scrollView: UIScrollView) {
        guard ClientDiagnosticsLog.shared.isEnabled, let window = scrollView.window else { return }
        let now = CACurrentMediaTime()
        guard now - scrollToTopRivalCheckedAt >= 5 else { return }
        scrollToTopRivalCheckedAt = now
        var claims: [String] = []
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            if view.isHidden || view.alpha < 0.01 { continue }
            if let candidate = view as? UIScrollView, candidate.scrollsToTop {
                let frame = candidate.convert(candidate.bounds, to: window)
                if frame.intersects(window.bounds) {
                    let mark = candidate === scrollView ? "*" : ""
                    claims.append(String(format: "%@%@@%.0f,%.0f,%.0fx%.0f", mark,
                                         String(describing: type(of: candidate)),
                                         frame.minX, frame.minY, frame.width, frame.height))
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        claims.sort()
        let signature = claims.joined(separator: "|")
        guard signature != scrollToTopRivalSignature else { return }
        scrollToTopRivalSignature = signature
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.scrollToTop.rivals", sessionID: diagnosticSessionID,
            detail: ["count": String(claims.count),
                     "views": String(signature.prefix(600))],
            dedupe: false)
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        // UIKit's status-bar tap is the only production caller. Its fly logs
        // as `timeline.mover start trigger=explicit` with a `reading(first
        // row)` placement and nothing else named its cause (b1968 line 3734:
        // 505 → -113 three seconds after a drawer open). One line per tap so
        // an unexplained fly to the top can be attributed.
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.scrollToTop", sessionID: diagnosticSessionID,
            detail: ["action": "tap",
                     "suspended": navigationSuspended ? "1" : "0",
                     "offsetY": String(format: "%.1f", scrollView.contentOffset.y)],
            dedupe: false)
        guard !navigationSuspended else { return false }
        if phase.phase == .decelerating {
            let transition = phase.apply(.didEndDecelerating)
            onPhaseChanged?(transition)
        }
        // The status-bar tap is reader intent: it invalidates any armed bottom
        // return, re-arms one near-top shot and ends the opening claim in the
        // bridge.
        pagingPolicy.readerMoved()
        markOpeningPlaced("tap")
        onReaderScrollToTop?()
        // Official interception (`0x101a3cb14 → 0x101a3d838`): UIKit's own
        // scroll-to-top is refused; the anchor model owns the motion.
        if historyPaging {
            // The page's apply re-pins its anchor and would overwrite the
            // fly; run the tap once the page settles.
            pendingScrollToTop = true
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.scrollToTop", sessionID: diagnosticSessionID,
                detail: ["action": "queued", "reason": "paging"], dedupe: false)
            return false
        }
        performScrollToTop()
        return false
    }

    /// The status-bar fly. A page settle still open would answer the next
    /// content-height change with `enforceReadingPlacement`, which reads the
    /// tap's `reading(first row)` placement as the page anchor and writes it
    /// in one frame (b1927: 1305/5573/13334/6516/1537 → -113, each inside a
    /// settle window). The tap is newer intent than the settle: end it first.
    private func performScrollToTop() {
        if historyAnchorSettling {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.scrollToTop", sessionID: diagnosticSessionID,
                detail: ["action": "endSettle"], dedupe: false)
            endHistoryAnchorSettling()
        }
        pagingPolicy.beginTopFly()
        anchorDriver?.requestStart()
        // Already at the top (or the tap was refused): nothing is flying, so
        // the held shot must not wait for an arrival that never comes.
        if anchorDriver?.state.motion != .flying, pagingPolicy.endTopFly() {
            maybeAutoLoadOlder(viewport)
        }
    }

    /// Runs a tap queued during a page request once the page is quiet.
    private func flushPendingScrollToTop() {
        guard pendingScrollToTop, !historyPaging, !historyAnchorSettling else { return }
        pendingScrollToTop = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isViewLoaded, !self.navigationSuspended,
                  !self.historyPaging else { return }
            self.performScrollToTop()
        }
    }

    /// A page request has fully finished (applied and settled, or ended
    /// without content). Queued taps run, and a thin page that left the
    /// reader at the top chains the next load.
    private func closeHistoryPageCycle() {
        flushPendingScrollToTop()
        guard historyPageCycleOpen, !historyPaging, !historyAnchorSettling else { return }
        historyPageCycleOpen = false
        guard isViewLoaded else { return }
        let added = layout.contentHeight - historyBeginContentHeight
        let nearTop = viewport.isMeasured
            && viewport.offsetY + viewport.topInset <= olderAutoLoadDistance(viewport)
        let chained = pagingPolicy.noteHistoryPageSettled(
            addedHeight: added, visibleHeight: viewport.visibleHeight,
            readerStillNearTop: nearTop)
        if chained {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.history.autoOlder", sessionID: diagnosticSessionID,
                detail: ["action": "chain", "added": String(Int(added.rounded())),
                         "n": String(pagingPolicy.thinPageChain)],
                dedupe: false)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isViewLoaded else { return }
                self.maybeAutoLoadOlder(self.viewport)
            }
        }
    }


}

// MARK: - Cell prefetching

extension TimelineCollectionController: UICollectionViewDataSourcePrefetching {
    /// Nothing to build here. Setting the prefetch data source is what makes
    /// UIKit materialize prepared cells for the rows just outside the viewport
    /// during the update cycle's idle phase; the provider already does the
    /// work, one row off the scroll frame. The previous attempt warmed cells
    /// by hand and returned them from the provider; UIKit's prefetch machinery
    /// asserts on a cell that did not come from `dequeueReusableCell`
    /// (b1029 SIGABRT), so the cells stay exclusively dequeued.
    func collectionView(_ collectionView: UICollectionView,
                        prefetchItemsAt indexPaths: [IndexPath]) {}

    func collectionView(_ collectionView: UICollectionView,
                        cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {}
}

/// Kill switch for registering the collection view as its page's top-edge
/// content scroll view from its first appearance (b1926), so the navigation
/// bar's soft scroll-edge blur is attached on the first frame instead of one
/// or two frames late.
/// `defaults write <bundle> TimelineTopEdgeBlurEarly.enabled -bool NO`
/// restores UIKit's own inference.
enum TimelineTopEdgeBlurEarly {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "TimelineTopEdgeBlurEarly.enabled") as? Bool ?? true
    }
}

/// Kill switch for keeping the request-time history anchor across the page
/// apply when the reader has not scrolled (and measuring a re-pin from the
/// same inset as begin/settle).
/// `defaults write <bundle> TimelineHistoryAnchorKeep.enabled -bool NO`
/// restores the b1924 apply-time re-pin.
enum TimelineHistoryAnchorKeep {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "TimelineHistoryAnchorKeep.enabled") as? Bool ?? true
    }
}

/// Kill switch for the status-bar top landing on the loading spinner row.
/// `defaults write <bundle> TimelineTopSpinnerPlacement.enabled -bool NO`
/// restores the b1923 target (first message, spinner under the title bar).
enum TimelineTopSpinnerPlacement {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "TimelineTopSpinnerPlacement.enabled") as? Bool ?? true
    }
}

/// Counts the app's transitions to the background. A diagnostics interval
/// that starts in one epoch and ends in another spanned a suspension, so its
/// wall time is not main-thread work.
@MainActor
enum TimelineAppLifecycleEpoch {
    private static var value = 0
    private static var observer: NSObjectProtocol?

    static var current: Int {
        installIfNeeded()
        return value
    }

    private static func installIfNeeded() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { value &+= 1 }
        }
    }
}
