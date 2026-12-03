import Foundation

/// The controlled exceptions whose height the controller keeps polling after
/// a fold/notice/tail reconfigure. Independent of the cell's one-time
/// self-measure: that is gated by the row's measured state, not this policy.
nonisolated enum TimelineRowHeightPolicy: Equatable {
    case measured
    /// Fold expansion, inline notice card, and other interactive row content.
    case interactive
    /// Queue/status block whose 12↔32 animation must not be clipped.
    case tail

    var acceptsPreferredHeight: Bool { self != .measured }
}

/// The two correction categories of the collection layout, kept apart because
/// they answer different questions and have different guards.
///
/// **A — pending measurement.** The row was applied before its measurement
/// finished. Measured height is the truth; the only question is whether the
/// content offset must move by the delta so the reader's visible text stays
/// put. A row whose top is above the viewport top — including a partially
/// visible one — moves the content below it, so it must be compensated. The
/// spike measured a 105pt jump when partially visible rows were excluded.
///
/// **B — cell self-sizing (controlled exceptions).** Fold, inline notice and
/// tail rows may grow from inside the cell. These follow OpenMinis's three
/// branches: fully above the viewport, visible and non-streaming, or streaming
/// while the bottom is pinned. Everything else updates height without moving
/// the offset and is corrected on the next settled frame.
///
/// Browsing: while the reader drags or decelerates, a cached row's **visible
/// growth** is applied immediately — the height write has no proven finger
/// gate and only the placement answer is withheld
/// (`EVIDENCE/round19/streaming.md` §1.5; the `isFingerOnTheList` consumer is
/// UNKNOWN). A row that starts at or above the viewport top pushes the rows
/// below it when it grows — the streaming thinking block above the answer
/// while the reader scrolls the body (2026-11-07). That growth parks until
/// the gesture ends; writing the offset back mid-gesture would fight
/// UIScrollView's own tracking. Only a row that starts below the viewport top
/// grows in place; it moves nothing the reader is looking at. A parked value
/// lands with the drag-end correction, which is where the official placement
/// is re-answered. A shrink is a correction the reader should not
/// see move, so it is parked too. An uncached row may take its first
/// measurement.
nonisolated struct TimelinePreferredAttributesDecision: Equatable {
    enum Height: Equatable {
        case accept
        case deferUntilSettled
    }

    let height: Height
    /// Offset delta to apply in the same layout pass. `nil` means the height
    /// update is applied without moving the content.
    let correction: CGFloat?

    static let accept = TimelinePreferredAttributesDecision(height: .accept, correction: nil)
    static let deferred = TimelinePreferredAttributesDecision(height: .deferUntilSettled, correction: nil)

    static func accept(correction: CGFloat?) -> Self {
        guard let correction, correction != 0 else { return .accept }
        return TimelinePreferredAttributesDecision(height: .accept, correction: correction)
    }

    /// OpenMinis's `scrollMode == .autoScrolling` analogue. A presented
    /// approval card or a reader in `.reading` mode is not pinning.
    static func isAutoScrollPinning(hasArmedBottomTarget: Bool,
                                    interactionPresented: Bool,
                                    userIsScrolling: Bool,
                                    mode: TimelineScrollState.Mode) -> Bool {
        hasArmedBottomTarget && !interactionPresented && !userIsScrolling && mode != .reading
    }

    /// Category A. `delta` is measured height minus the height the layout
    /// currently displays.
    static func pendingMeasurement(delta: CGFloat,
                                   cellMinY: CGFloat,
                                   cellMaxY: CGFloat,
                                   viewportTop: CGFloat,
                                   isStreaming: Bool,
                                   isAutoScrollPinning: Bool,
                                   isTracking: Bool,
                                   isDecelerating: Bool,
                                   keyboardTransition: Bool,
                                   suppressContentOffsetAdjustment: Bool,
                                   hasCachedHeight: Bool) -> Self {
        let isBrowsing = isTracking || isDecelerating
        // `EVIDENCE/round19/streaming.md` §1.5: while dragging/coasting the
        // reducer produces no place, but the height is still written
        // (`rowMeasured` has no proven finger branch; the `isFingerOnTheList`
        // consumer is UNKNOWN). A shrink stays parked so the reader never
        // sees the row shorten under the gesture. A first measurement is a
        // new row entering, not a change, and is never parked; parking it
        // left the content height at the estimate and the bottom shortfall
        // the gate measured at 728 pt.
        if isBrowsing, hasCachedHeight {
            // A row that starts at or above the viewport top pushes every row
            // below it when it grows — the streaming thinking block above the
            // answer, while the reader scrolls the body. Applying that under
            // the finger moves the text the reader is looking at, and writing
            // the offset back mid-gesture fights UIScrollView's own tracking,
            // so it parks until the gesture ends; the row's own bottom edge is
            // clipped for that moment. A row below the top grows downward and
            // moves nothing the reader is looking at, so it lands now.
            guard delta > 0, cellMaxY > viewportTop, cellMinY >= viewportTop else {
                return .deferred
            }
            return .accept
        }
        if isBrowsing || keyboardTransition || suppressContentOffsetAdjustment { return .accept }
        // The placement anchor is the row that contains the viewport top: a
        // change there grows downward without moving the offset. Only a row
        // entirely above the anchor pushes everything the reader sees.
        if cellMaxY <= viewportTop { return .accept(correction: delta) }
        // Streaming while pinned is left to the anchor driver as well. The
        // official streaming catch-up is the 0.4 s ease (`0x1019deecc`);
        // re-pinning the offset in the same layout frame bypassed the
        // animator and read as instant jumps once a reply grew past one
        // screen (2026-10-29). The driver's `.end` placement eases to the new
        // bottom on every content-height change.
        return .accept
    }

    /// Offset compensation for a height change applied outside an update
    /// transaction, following the official placement anchor: the anchor is the
    /// row that contains the viewport top. Only a row entirely above it
    /// (`cellMaxY <= viewportTop`) pushes the visible content, so only that
    /// change adjusts the offset. A change on the anchor or below grows inside
    /// the layout and leaves the reader's offset alone.
    static func heightChangeCorrection(delta: CGFloat,
                                       cellMaxY: CGFloat,
                                       viewportTop: CGFloat) -> CGFloat? {
        guard delta != 0, cellMaxY <= viewportTop else { return nil }
        return delta
    }

    /// Offset compensation while an explicit fly runs. A fly realizes rows at
    /// their estimate as they enter the viewport; moving up, each one enters
    /// through the top edge, partly visible, and its first real height used to
    /// grow it downward — every row under it jumped by the estimate error
    /// mid-glide and again on landing (status-bar back-to-top, 2026-12-03).
    /// During the fly the reader is not reading a row, so the anchor is the
    /// band on screen: any row that starts above the viewport top (fully above
    /// or straddling it) grows upward instead. The Mover adopts the moved
    /// offset with its velocity, and its target is re-read from the placement
    /// (first row top / live bottom), so the glide absorbs the extra distance.
    static func explicitFlyCorrection(delta: CGFloat,
                                      cellMinY: CGFloat,
                                      viewportTop: CGFloat) -> CGFloat? {
        guard delta != 0, cellMinY < viewportTop - 0.5 else { return nil }
        return delta
    }

    /// Whether a height change on this row moves anything the reader can see.
    /// The row itself, or any row below it; a row entirely below the viewport
    /// moves nothing visible, and a row entirely above it only matters while
    /// content still reaches into the viewport below.
    static func heightChangeAffectsVisibleRows(cellMinY: CGFloat,
                                               cellMaxY: CGFloat,
                                               contentHeight: CGFloat,
                                               viewportTop: CGFloat,
                                               viewportBottom: CGFloat) -> Bool {
        if cellMaxY <= viewportTop {
            return contentHeight > viewportTop && viewportBottom > viewportTop
        }
        if cellMinY >= viewportBottom {
            return false
        }
        return true
    }

    /// Category B. `delta` is the cell's preferred height minus the layout's
    /// current height.
    static func selfSizing(delta: CGFloat,
                           cellMinY: CGFloat,
                           cellMaxY: CGFloat,
                           viewportTop: CGFloat,
                           viewportBottom: CGFloat,
                           isStreaming: Bool,
                           isAutoScrollPinning: Bool,
                           isTracking: Bool,
                           isDecelerating: Bool,
                           keyboardTransition: Bool,
                           hasCachedHeight: Bool) -> Self {
        let isBrowsing = isTracking || isDecelerating
        // `EVIDENCE/round19/streaming.md` §1.5: while dragging/coasting the
        // reducer produces no place, but the height is still written
        // (`rowMeasured` has no proven finger branch; the `isFingerOnTheList`
        // consumer is UNKNOWN). A growth below the viewport top therefore
        // lands without moving the offset — deferring it clipped the
        // streaming row (`TimelineHostingCell.clipsToBounds`) until the
        // scroll ended. A growth entirely above the viewport would shift
        // everything the reader sees; it parks, and the drag-end correction
        // (`heightChangeCorrection`) keeps the anchor, which is where the
        // official placement is re-answered. A shrink stays parked so the
        // reader never sees the row shorten under the gesture. A first
        // measurement is a new row entering, not a change, and is never
        // parked; parking it left the content height at the estimate and the
        // bottom shortfall the gate measured at 728 pt.
        if isBrowsing, hasCachedHeight {
            return delta > 0 && cellMaxY > viewportTop ? .accept : .deferred
        }
        if isBrowsing || keyboardTransition { return .accept }
        // 1. Fully above the placement anchor (the row containing the
        //    viewport top): its growth pushes everything the reader sees.
        if cellMaxY <= viewportTop { return .accept(correction: delta) }
        // 2. The anchor row itself and anything below it grow inside the
        //    layout: the reader's offset does not move. The old rule
        //    compensated every visible row, which threw a growing row off the
        //    top of the screen (the device gate measured 388 pt).
        // 3. Streaming while pinned to the bottom is still left to the anchor
        //    driver. The official streaming catch-up is the 0.4 s ease
        //    (`0x1019deecc`); re-pinning the offset in the same layout frame
        //    bypassed that animator, so a growing tail read as a series of
        //    instant jumps ("长文没有滚动动画", 2026-10-29). The target stays
        //    `.end`, so the driver eases to the new bottom on every growth.
        //    `isStreaming`/`isAutoScrollPinning` remain part of the model's
        //    input for the browsing/measurement rules above.
        // 4. Everything else, including a partially visible non-streaming row:
        //    height applies, offset waits for the next settled correction.
        return .accept
    }
}
