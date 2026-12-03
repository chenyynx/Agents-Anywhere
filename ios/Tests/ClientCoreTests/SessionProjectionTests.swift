import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct SessionProjectionTests {
    @Test func reopeningKeepsItsBoundaryThroughRecoveryAndLiveUpdates() throws {
        let items = try (1...250).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: items), maximumItems: 1000)
        let trimmed = projection.limitToLatest(100)
        #expect(trimmed)
        #expect(projection.data.items.map(\.orderSeq) == Array(151...250))
        #expect(projection.data.hasOlderItems && projection.data.cursor == "seq:10")
        try projection.apply(event("timeline.item_updated", seq: 11, payload: [
            "item": itemObject(id: "item-50", order: 50, revision: 2, seq: 11)]))
        #expect(projection.data.items.count == 100 && projection.data.items.first?.orderSeq == 151)
        try projection.apply(event("timeline.item_updated", seq: 12, payload: [
            "item": itemObject(id: "item-200", order: 200, revision: 2, seq: 12, text: "Updated")]))
        #expect(projection.data.items.first { $0.id == "item-200" }?.displayText == "Updated")
        try projection.apply(event("timeline.item_created", seq: 13, payload: [
            "item": itemObject(id: "item-251", order: 251, seq: 13)]))
        #expect(projection.data.items.count == 101 && projection.data.items.last?.orderSeq == 251)
        #expect(projection.data.cursor == "seq:13")
    }

    @Test func singleItemEventsKeepOrderBoundsAndIdentity() throws {
        let items = try [1, 2, 3].map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: items), maximumItems: 3)
        // A created item past the window trims the oldest row and marks older history.
        try projection.apply(event("timeline.item_created", seq: 11, payload: ["item": itemObject(id: "item-4", order: 4, seq: 11)]))
        #expect(projection.data.items.map(\.id) == ["item-2", "item-3", "item-4"] && projection.data.hasOlderItems)
        // Stale revisions never replace a newer row; equal revisions follow updatedSeq.
        try projection.apply(event("timeline.item_updated", seq: 12, payload: ["item": itemObject(id: "item-3", order: 3, revision: 0, seq: 12, text: "Stale")]))
        #expect(projection.data.items[1].displayText == "Hello")
        try projection.apply(event("timeline.item_updated", seq: 13, payload: ["item": itemObject(id: "item-3", order: 3, revision: 1, seq: 13, text: "Fresh")]))
        #expect(projection.data.items[1].displayText == "Fresh" && projection.data.items.count == 3)
        // An item that moves to another orderSeq is relocated, not duplicated.
        try projection.apply(event("timeline.item_updated", seq: 14, payload: ["item": itemObject(id: "item-2", order: 9, revision: 2, seq: 14)]))
        #expect(projection.data.items.map(\.id) == ["item-3", "item-4", "item-2"])
        // Equality is decided by identity fields plus the wire tree, never by hash alone.
        let a: V2TimelineItem = try decode(itemObject(text: "A"))
        let b: V2TimelineItem = try decode(itemObject(text: "B"))
        let again: V2TimelineItem = try decode(itemObject(text: "A"))
        #expect(a != b && a == again && a.hashValue == again.hashValue)
    }

    @Test func allBackendSessionStatusesAndFutureStatesDecodeInMetadata() throws {
        for status in ["idle", "waiting", "pending", "running", "stopping", "waiting_approval", "error", "blocked"] {
            var raw = try fixtureObject("session")["session"] as! [String: Any]
            raw["status"] = status
            let meta: V2SessionMeta = try decode(raw)
            #expect(meta.status.rawValue == status)
        }
        var raw = try fixtureObject("session")["session"] as! [String: Any]
        raw["status"] = "future_status"; raw["connectorStatus"] = "future_presence"
        let meta: V2SessionMeta = try decode(raw)
        #expect(meta.status == .unknown && meta.connectorStatus == .unknown)
    }

    @Test func sameSequenceLiveTransitionsAreNotDeduplicated() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 100)
        var state = try fixtureObject("state")["state"] as! [String: Any]
        state["status"] = "running"
        let running = try event("runtime.state.updated", id: "A", payload: ["state": state])
        state["status"] = "idle"
        let idle = try event("runtime.state.updated", id: "B", payload: ["state": state])
        try projection.apply(running); try projection.apply(idle); try projection.apply(running)
        #expect(projection.data.state?.status == .running)
        #expect(projection.data.cursor == "seq:10")
    }

    /// The runtime state is a level, ordered by its own `updatedSeq` — never by
    /// the session's timeline cursor. The live idle frame shares its bucket's
    /// sequence with the row upserts, so the cursor has already advanced past
    /// it; dropping that frame left the turn looking open until the next gap's
    /// recovery delivered it again, which delayed the copy/share footer and
    /// the completion cue by ~1 s (device 2026-11-17).
    @Test func aStateFrameBehindTheCursorStillAppliesByItsOwnRevision() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 100)
        let base = projection.data.state?.updatedSeq ?? 0
        var state = try fixtureObject("state")["state"] as! [String: Any]
        state["status"] = "running"
        state["updatedSeq"] = base + 10
        try projection.apply(event("runtime.state.updated", seq: 1000, id: "run", payload: ["state": state]))
        #expect(projection.data.state?.status == .running)
        // The state frame applies but never advances the timeline cursor: a
        // recovery reads `after` this cursor, so advancing it across rows the
        // client never received would lose them for good.
        #expect(projection.data.cursor == "seq:10")
        // The timeline moves the cursor past the state's own sequence.
        try projection.apply(event("timeline.item_updated", seq: 1010, id: "row", payload: [
            "item": itemObject(id: "item", order: 1, revision: 2, seq: 1010)]))
        state["status"] = "idle"
        state["updatedSeq"] = base + 15
        try projection.apply(event("runtime.state.updated", seq: 1020, id: "idle", payload: ["state": state]))
        #expect(projection.data.state?.status == .idle)
        #expect(projection.data.cursor == "seq:1010")
        // An older state never regresses the projection, whatever its frame
        // sequence says.
        state["status"] = "running"
        state["updatedSeq"] = base + 14
        try projection.apply(event("runtime.state.updated", seq: 1005, id: "stale", payload: ["state": state]))
        #expect(projection.data.state?.status == .idle)
    }

    @Test func aLiveReadDoesNotRollBackANewerStateFrame() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 100)
        let base = projection.data.state?.updatedSeq ?? 0
        var state = try fixtureObject("state")["state"] as! [String: Any]
        state["status"] = "idle"
        state["updatedSeq"] = base + 30
        try projection.apply(event("runtime.state.updated", seq: 1030, id: "idle", payload: ["state": state]))
        state["status"] = "running"
        state["updatedSeq"] = base + 20
        let liveState = try decode(state, as: V2RuntimeState.self)
        projection.applyLive(V2SessionLiveState(
            state: liveState,
            capabilities: try fixture("capabilities", as: V2RuntimeCapabilityResponse.self).capabilitySet,
            notices: []))
        #expect(projection.data.state?.status == .idle)
    }

    @Test func timelineUsesRevisionAndHistoryDoesNotAcknowledgeEvents() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(hasMore: true), maximumItems: 3)
        let newer = try itemObject(revision: 3, seq: 11, text: "Streamed")
        let update = try event("timeline.item_updated", seq: 11, id: "once", payload: ["item": newer])
        try projection.apply(update); try projection.apply(update)
        let page = V2SessionTimelinePage(sessionId: "session", items: [try decode(itemObject(revision: 1))], nextSeq: 1000, hasMore: false, serverTime: nil)
        projection.applyHistory(page)
        #expect(projection.data.items.count == 1)
        #expect(projection.data.items[0].revision == 3)
        #expect(projection.data.cursor == "seq:11")
    }

    @Test func boundedHistoryWindowAndReturningToLatest() throws {
        let recent = try [itemObject(id: "3", order: 3), itemObject(id: "4", order: 4)]
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent, hasMore: true), maximumItems: 3)
        let older = try [itemObject(id: "1", order: 1), itemObject(id: "2", order: 2)].map { try decode($0, as: V2TimelineItem.self) }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older, nextSeq: 50, hasMore: false, serverTime: nil))
        // Browsing history keeps both sides even past the idle window; the
        // reader's newer rows are never dropped to make the list shorter.
        #expect(projection.data.items.map(\.id) == ["1", "2", "3", "4"])
        #expect(!projection.data.hasOlderItems)
        #expect(!projection.data.hasNewerItems)
        // The anchored window is never trimmed and its newest edge is the
        // server's: a contiguous live create appends below the reader (no
        // deferral, no newer flag), so the return to the bottom is a scroll.
        let appended = try projection.apply(event("timeline.item_created", seq: 11, payload: ["item": itemObject(id: "5", order: 5, seq: 11)]))
        #expect(appended?.wasInserted == true)
        #expect(appended?.deferredNewer == false)
        #expect(projection.data.items.map(\.id) == ["1", "2", "3", "4", "5"])
        #expect(!projection.data.hasNewerItems)
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: try recent.map { try decode($0) }, nextSeq: 11, hasMore: true, serverTime: nil))
        // An explicit latest page (the reader returned) keeps the loaded
        // history; only the live-edge safety ceiling (3 here) drops the
        // far-old side.
        #expect(projection.data.items.map(\.id) == ["3", "4", "5"])
        #expect(projection.data.hasOlderItems)
        #expect(!projection.data.hasNewerItems)
    }

    /// The local-first latest page and the network reconcile both arrive as
    /// pages smaller than the loaded window. Neither may replace that window:
    /// the reader who loaded the whole history keeps it after a return to the
    /// newest edge.
    @Test func aLatestPageKeepsTheHistoryTheReaderAlreadyLoaded() throws {
        let all = try (1...12).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: all), maximumItems: 1000)
        let local = try (10...12).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: local,
            nextSeq: 12, hasMore: true, serverTime: nil))
        #expect(projection.data.items.map(\.orderSeq) == Array(1...12))
        let network = try (7...12).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: network,
            nextSeq: 12, hasMore: true, serverTime: nil))
        #expect(projection.data.items.map(\.orderSeq) == Array(1...12))
    }

    /// A stale local-first page's background reconcile must land while the
    /// reader is paged into history: it fills the newest gap (the arriving
    /// reply) and keeps the anchored window. Clearing the anchor turned the
    /// merge into a newest-`maximumItems` trim and dropped the reader's pages
    /// (device report 2026-10-31 08:31).
    @Test func aLatestReconcileKeepsTheAnchoredHistoryWindow() throws {
        let recent = try (21...40).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 20)
        let older = try (1...20).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 40, hasMore: true, serverTime: nil), anchorOrderSeq: 25)
        #expect(projection.data.items.map(\.orderSeq) == Array(1...40))
        let latest = try (31...41).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: latest,
            nextSeq: 41, hasMore: true, serverTime: nil), keepingAnchor: true)
        #expect(projection.data.items.map(\.orderSeq) == Array(1...41))
        #expect(!projection.data.hasNewerItems)
    }

    /// A `timeline.snapshot` is the server's complete timeline (rows absent are
    /// deletions), but replacing it must keep the reader's anchored browse
    /// window; the old path cleared the anchor and trimmed to the idle
    /// `maximumItems`, collapsing 498 items to 199 right after a send (device
    /// 2026-10-31 14:43: offset 88831 → 40145).
    @Test func aSnapshotReplacementKeepsTheAnchoredBrowseWindow() throws {
        let recent = try (21...40).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 20)
        let older = try (1...20).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 40, hasMore: true, serverTime: nil), anchorOrderSeq: 25)
        #expect(projection.data.items.map(\.orderSeq) == Array(1...40))
        // The complete server timeline still holds every row.
        let snapshotItems = try (1...41).map { try itemObject(id: "item-\($0)", order: $0) }
        try projection.apply(event("timeline.snapshot", seq: 41, payload: ["items": snapshotItems]))
        #expect(projection.data.items.map(\.orderSeq) == Array(1...41))
        #expect(!projection.data.hasNewerItems)
    }

    @Test func aRecoverySnapshotKeepsTheHeldOlderWindow() throws {
        // Device 2026-11-22 11:01: the recovery page is the newest 300 rows
        // with hasMore=1, but the reader held 526. Replacing the window with
        // the page collapsed the grouping and jumped the viewport; the held
        // rows under the page must survive.
        let heldRows = try (1...40).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        let page = try (21...40).map { try itemObject(id: "item-\($0)", order: $0) }
        var rebuilt = V2SessionProjection(
            snapshot: try snapshot(items: page, hasMore: true), maximumItems: 1000)
        #expect(rebuilt.data.items.map(\.orderSeq) == Array(21...40))
        #expect(rebuilt.mergeHeldWindow(heldRows) == 20)
        #expect(rebuilt.data.items.map(\.orderSeq) == Array(1...40))
        #expect(rebuilt.data.hasOlderItems)
    }

    @Test func aRecoverySnapshotWithACompleteTimelineReplacesTheWindow() throws {
        let heldRows = try (1...40).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        let page = try (21...40).map { try itemObject(id: "item-\($0)", order: $0) }
        var rebuilt = V2SessionProjection(
            snapshot: try snapshot(items: page, hasMore: false), maximumItems: 1000)
        // A complete timeline means the missing rows are deletions; nothing
        // is grafted back.
        #expect(rebuilt.mergeHeldWindow(heldRows) == 0)
        #expect(rebuilt.data.items.map(\.orderSeq) == Array(21...40))
    }

    @Test func aRecoverySnapshotWithADisjointRangeReplacesTheWindow() throws {
        let heldRows = try (1...40).map {
            try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
        }
        let page = try (500...520).map { try itemObject(id: "item-\($0)", order: $0) }
        var rebuilt = V2SessionProjection(
            snapshot: try snapshot(items: page, hasMore: true), maximumItems: 1000)
        #expect(rebuilt.mergeHeldWindow(heldRows) == 0)
        #expect(rebuilt.data.items.map(\.orderSeq) == Array(500...520))
    }

    @Test func aRecoverySnapshotRowWinsOverAnOlderHeldTwin() throws {
        let heldRows = try [1, 2, 30].map {
            try decode(itemObject(id: "item-\($0)", order: $0, revision: 1, text: "held"),
                       as: V2TimelineItem.self)
        }
        let page = try [30, 31, 32].map {
            try itemObject(id: "item-\($0)", order: $0, revision: 3, text: "page")
        }
        var rebuilt = V2SessionProjection(
            snapshot: try snapshot(items: page, hasMore: true), maximumItems: 1000)
        #expect(rebuilt.mergeHeldWindow(heldRows) == 2)
        #expect(rebuilt.data.items.map(\.orderSeq) == [1, 2, 30, 31, 32])
        #expect(rebuilt.data.items.first { $0.id == "item-30" }?.displayText == "page")
    }

    @Test func aRepairPageReplacesStaleTurnIdsInPlace() throws {
        func turnItem(_ order: Int, turn: String, revision: Int = 1) throws -> [String: Any] {
            var item = try itemObject(id: "item-\(order)", order: order,
                                      revision: revision, text: "row \(order)")
            item["source"] = ["turnId": turn]
            return item
        }
        // Device 2026-11-22: a recovery page refreshed 21...40 with canonical
        // turn ids while the grafted 1...20 kept the ids they had before the
        // re-key. The repair page must replace them in place, without moving
        // the live tail or the window bounds.
        let held = try (1...40).map {
            try decode(turnItem($0, turn: "old"), as: V2TimelineItem.self)
        }
        var rebuilt = V2SessionProjection(
            snapshot: try snapshot(items: try (21...40).map {
                try turnItem($0, turn: "new", revision: 2)
            }, hasMore: true),
            maximumItems: 1000)
        #expect(rebuilt.mergeHeldWindow(held) == 20)
        #expect(rebuilt.data.items.first { $0.orderSeq == 1 }?.turnId == "old")
        #expect(rebuilt.isFollowingLatest)

        let repair = V2SessionTimelinePage(
            sessionId: "session",
            items: try (1...20).map {
                try decode(turnItem($0, turn: "new", revision: 2), as: V2TimelineItem.self)
            },
            nextSeq: 100, hasMore: false, serverTime: nil)
        #expect(rebuilt.mergeRepairPage(repair) == 0)
        #expect(rebuilt.data.items.map(\.orderSeq) == Array(1...40))
        #expect(rebuilt.data.items.allSatisfy { $0.turnId == "new" })
        #expect(rebuilt.isFollowingLatest)
    }

    @Test func historyWindowKeepsTheVisibleAnchorAndTheNewestTail() throws {
        // Latest page 481...500; the reader is at 495 near the tail. One older
        // page arrives with the visible anchor at 495.
        let recent = try (481...500).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 20)
        let older = try (461...480).map { try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self) }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 500, hasMore: false, serverTime: nil), anchorOrderSeq: 495)
        #expect(projection.data.items.map(\.orderSeq) == Array(461...500))
        #expect(projection.data.items.contains { $0.orderSeq == 495 })
        #expect(!projection.data.hasOlderItems)
        #expect(!projection.data.hasNewerItems)
    }

    @Test func historyBrowsingKeepsTheFarNewestEnd() throws {
        // The reader is near the old end. Browsing must still keep the newer
        // rows the reader already has; only returning to the newest edge may
        // trim the idle window.
        let recent = try (481...500).map { try itemObject(id: "item-\($0)", order: $0) }
        // The opening window holds all 20 rows, so the history page below is
        // the only thing that could drop the far-newest end.
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 20)
        let older = try (461...480).map { try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self) }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 500, hasMore: false, serverTime: nil), anchorOrderSeq: 465)
        #expect(projection.data.items.map(\.orderSeq) == Array(461...500))
        #expect(!projection.data.hasOlderItems)
        #expect(!projection.data.hasNewerItems)
    }

    @Test func returningToTheNewestEdgeStopsAnchoringLiveRows() throws {
        let recent = try (481...500).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 20)
        let older = try (461...480).map { try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self) }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 500, hasMore: false, serverTime: nil), anchorOrderSeq: 495)
        projection.followLatest()
        try projection.apply(event("timeline.item_created", seq: 501, payload: [
            "item": itemObject(id: "item-501", order: 501, seq: 501)]))
        #expect(projection.data.items.map(\.orderSeq) == Array(482...501))
    }

    /// The 2026-11-01 incident shape: the cached window ends at order 3 and
    /// already knows it is behind; a live row at order 9 cannot be inserted
    /// (orders 4...8 are missing from both), so the projection defers it and
    /// only the latest page brings it back.
    @Test func aLiveRowBeyondAStaleWindowIsDeferredUntilTheLatestPage() throws {
        let recent = try [3].map { try itemObject(id: "item-\($0)", order: $0, seq: 30) }
        var projection = V2SessionProjection(archive: try snapshot(items: recent, hasMore: true),
                                             hasNewerItems: true, maximumItems: 100)
        let outcome = try projection.apply(event("timeline.item_created", seq: 40, payload: [
            "item": itemObject(id: "item-9", order: 9, seq: 40, text: "Late")]))
        #expect(outcome?.deferredNewer == true)
        #expect(!projection.data.items.contains { $0.id == "item-9" })
        #expect(projection.data.hasNewerItems)
        #expect(projection.isFollowingLatest)

        let page = try [3, 9].map {
            try decode(itemObject(id: "item-\($0)", order: $0, seq: 40), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: page,
            nextSeq: 40, hasMore: true, serverTime: nil))
        #expect(projection.data.items.map(\.orderSeq) == [3, 9])
        #expect(!projection.data.hasNewerItems)
    }

    /// A settled row always wins over an active one, even when its sequence is
    /// older: a missed terminal update used to leave a step spinning in the
    /// cached history forever (device 2026-11-01).
    @Test func aTerminalStatusReplacesAnActiveRowWithAnOlderSequence() throws {
        var held = try itemObject(id: "step", order: 1, revision: 5, seq: 50)
        held["status"] = "running"
        var projection = V2SessionProjection(snapshot: try snapshot(items: [held]),
                                             maximumItems: 100)
        #expect(projection.data.items.first?.status == .running)

        var settled = try itemObject(id: "step", order: 1, revision: 4, seq: 40)
        settled["status"] = "done"
        try projection.apply(event("timeline.item_updated", seq: 40,
                                   payload: ["item": settled]))
        #expect(projection.data.items.first?.status == .done)
    }

    /// A latest page selected before a deferred row existed must not clear the
    /// flag: the row would be lost with the event cursor already past it.
    @Test func anOlderPageDoesNotHideTheDeferredRow() throws {
        let recent = try [3].map { try itemObject(id: "item-\($0)", order: $0, seq: 30) }
        var projection = V2SessionProjection(archive: try snapshot(items: recent, hasMore: true),
                                             hasNewerItems: true, maximumItems: 100)
        _ = try projection.apply(event("timeline.item_created", seq: 40, payload: [
            "item": itemObject(id: "item-9", order: 9, seq: 40, text: "Late")]))
        #expect(projection.data.hasNewerItems)

        // The in-flight page was selected before item-9 existed: it stops at 8.
        let stalePage = try [3, 8].map {
            try decode(itemObject(id: "item-\($0)", order: $0, seq: 20), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: stalePage,
            nextSeq: 39, hasMore: true, serverTime: nil))
        #expect(!projection.data.items.contains { $0.id == "item-9" })
        #expect(projection.data.hasNewerItems,
                "an older page must not hide the deferred row")

        // The read that does carry item-9 settles the window.
        let freshPage = try [3, 8, 9].map {
            try decode(itemObject(id: "item-\($0)", order: $0, seq: 40), as: V2TimelineItem.self)
        }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: freshPage,
            nextSeq: 40, hasMore: true, serverTime: nil))
        #expect(projection.data.items.contains { $0.id == "item-9" })
        #expect(!projection.data.hasNewerItems)
    }

    /// 2026-12-03: paging history past the live-edge ceiling must keep the
    /// newest rows; the old 10k browse budget dropped them and the return
    /// to the bottom had to re-read the latest page.
    @Test func historyPagingPastTheCeilingNeverDropsTheNewestEdge() throws {
        let recent = try (41...50).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent, hasMore: true),
                                             maximumItems: 10)
        for start in stride(from: 31, through: 1, by: -10) {
            let page = try (start...(start + 9)).map {
                try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self)
            }
            projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: page,
                nextSeq: 50, hasMore: start > 1, serverTime: nil), anchorOrderSeq: start + 10)
        }
        #expect(projection.data.items.map(\.orderSeq) == Array(1...50))
        #expect(!projection.data.hasNewerItems)
        #expect(!projection.data.hasOlderItems)
        // A live row while browsing appends; still nothing to re-read.
        try projection.apply(event("timeline.item_created", seq: 51, payload: [
            "item": itemObject(id: "item-51", order: 51, seq: 51)]))
        #expect(projection.data.items.last?.orderSeq == 51)
        #expect(projection.data.items.count == 51)
        #expect(!projection.data.hasNewerItems)
    }

    /// A window that already knows it is behind still defers live rows while
    /// the reader browses: appending would leave a hole in the transcript.
    @Test func anAnchoredWindowThatIsBehindStillDefersLiveRows() throws {
        let recent = try (11...20).map { try itemObject(id: "item-\($0)", order: $0, seq: 20) }
        var projection = V2SessionProjection(archive: try snapshot(items: recent, hasMore: true),
                                             hasNewerItems: true, maximumItems: 100)
        let older = try (1...10).map {
            try decode(itemObject(id: "item-\($0)", order: $0, seq: 20), as: V2TimelineItem.self)
        }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 20, hasMore: false, serverTime: nil), anchorOrderSeq: 12)
        #expect(projection.data.hasNewerItems)
        let outcome = try projection.apply(event("timeline.item_created", seq: 40, payload: [
            "item": itemObject(id: "item-30", order: 30, seq: 40)]))
        #expect(outcome?.deferredNewer == true)
        #expect(!projection.data.items.contains { $0.id == "item-30" })
        #expect(projection.data.hasNewerItems)
    }

    @Test func historyPagingNeverDropsTheNewestRowsUntilTheWindowIsFull() throws {
        let recent = try (101...300).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: recent), maximumItems: 1000)
        let older = try (1...100).map { try decode(itemObject(id: "item-\($0)", order: $0), as: V2TimelineItem.self) }
        projection.applyHistory(V2SessionTimelinePage(sessionId: "session", items: older,
            nextSeq: 300, hasMore: false, serverTime: nil), anchorOrderSeq: 101)
        #expect(projection.data.items.map(\.orderSeq) == Array(1...300))
        #expect(!projection.data.hasOlderItems)
        #expect(!projection.data.hasNewerItems)
    }

    @Test func localLatestCanKeepTheNewerFlagUntilTheNetworkConfirms() throws {
        let seed = try [itemObject(id: "2", order: 2, seq: 2), itemObject(id: "3", order: 3, seq: 3),
                        itemObject(id: "4", order: 4, seq: 4)].map { try decode($0, as: V2TimelineItem.self) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: [
            try itemObject(id: "2", order: 2, seq: 2), try itemObject(id: "3", order: 3, seq: 3),
            try itemObject(id: "4", order: 4, seq: 4)]), maximumItems: 3)
        let local = try [itemObject(id: "3", order: 3, seq: 3), itemObject(id: "4", order: 4, seq: 4)]
            .map { try decode($0, as: V2TimelineItem.self) }
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: local,
            nextSeq: 4, hasMore: true, serverTime: nil), hasNewerAfterApply: true)
        // The local page updates the newest side; the older loaded row stays.
        #expect(projection.data.items.map(\.id) == ["2", "3", "4"])
        #expect(projection.data.hasNewerItems)
        projection.applyLatest(V2SessionTimelinePage(sessionId: "session", items: seed,
            nextSeq: 4, hasMore: true, serverTime: nil))
        #expect(!projection.data.hasNewerItems)
    }

    @Test func lateLatestPagePreservesNewerSocketChanges() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 3)
        try projection.apply(event("timeline.item_updated", seq: 11, payload: ["item": itemObject(revision: 2, seq: 11)]))
        projection.applyLatest(try fixture("timeline"))
        #expect(projection.data.items[0].revision == 2)
        #expect(projection.data.cursor == "seq:11")
    }

    @Test func resetReplacesTimelineAndUnknownEventsRemainAccessible() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 2)
        try projection.apply(event("timeline.snapshot", seq: 11, payload: ["items": []]))
        #expect(projection.data.items.isEmpty)
        let extensionEvent = try event("vendor.progress", seq: 12, payload: ["progress": 0.5])
        try projection.apply(extensionEvent)
        #expect(projection.data.lastExtensionEvent == extensionEvent)
        try projection.apply(event("session.subscribed", seq: 999))
        #expect(projection.data.cursor == "seq:12")
        try projection.apply(event("timeline.item_created", seq: 13, sessionID: "another", payload: ["item": itemObject()]))
        #expect(projection.data.items.isEmpty)
    }

    /// The live socket now takes a single-row fast path instead of the batch
    /// merge. Every invariant the batch path enforced — ordered by
    /// `(orderSeq, id)`, unique ids, bounded window, newest revision wins —
    /// must still hold after a random sequence of creates, updates and moves.
    @Test func singleItemFastPathKeepsOrderUniquenessAndWindow() throws {
        let seed = try (1...20).map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(snapshot: try snapshot(items: seed), maximumItems: 8)
        var expectedRevision = Dictionary(uniqueKeysWithValues: (1...20).map { ("item-\($0)", 1) })
        var generator = SystemRandomNumberGenerator()
        for step in 0..<300 {
            let order = Int.random(in: 1...30, using: &generator)
            let id = "item-\(order)"
            let revision = Int.random(in: 2...5, using: &generator)
            let seq = 100 + step
            let update = try event("timeline.item_created", seq: seq, payload: [
                "item": itemObject(id: id, order: order, revision: revision, seq: seq)])
            try projection.apply(update)
            expectedRevision[id] = max(expectedRevision[id] ?? 0, revision)
        }
        let items = projection.data.items
        #expect(items.count <= 8)
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(zip(items, items.dropFirst()).allSatisfy {
            ($0.0.orderSeq, $0.0.id) < ($0.1.orderSeq, $0.1.id)
        })
        for item in items {
            #expect(item.revision == expectedRevision[item.id])
        }
    }

    @Test func runtimeIdentityAndFreshnessAreSeparateFromCachedContent() throws {
        var projection = V2SessionProjection(snapshot: try snapshot(), maximumItems: 2)
        let live = V2SessionLiveState(state: try fixture("state", as: V2RuntimeStateResponse.self).state,
                                    capabilities: try fixture("capabilities", as: V2RuntimeCapabilityResponse.self).capabilitySet, notices: [])
        projection.applyLive(live)
        #expect(projection.data.liveStateIsFresh)
        var state = try fixtureObject("state")["state"] as! [String: Any]
        state["runtimeId"] = "another"
        try projection.apply(event("runtime.state.updated", payload: ["state": state]))
        #expect(projection.data.state?.runtimeId == "rti_work")
        projection.markStale()
        #expect(!projection.data.liveStateIsFresh)
        #expect(projection.data.items.count == 1)
    }

    /// A late row that lands inside the held window is the client-side
    /// counterpart of the server's live placement. The diagnostics trail must
    /// carry its id, position and immediate neighbours so the two logs can be
    /// matched without message content.
    @Test func midWindowInsertionIsRecordedInClientDiagnostics() throws {
        let log = diagnosticsLog()
        let seed = try [1, 2, 4].map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(
            snapshot: try snapshot(items: seed),
            maximumItems: 100,
            diagnostics: log
        )
        try projection.apply(event(
            "timeline.item_created",
            seq: 11,
            payload: ["item": itemObject(id: "item-3", order: 3, seq: 11)]
        ))
        let entry = try #require(
            diagnosticsEntries(log).first { $0.kind == "timeline.row.inserted" }
        )
        #expect(entry.sessionID == "session")
        #expect(entry.detail["id"] == "item-3")
        #expect(entry.detail["orderSeq"] == "3")
        #expect(entry.detail["prevId"] == "item-2")
        #expect(entry.detail["prevOrder"] == "2")
        #expect(entry.detail["nextId"] == "item-4")
        #expect(entry.detail["nextOrder"] == "4")
        #expect(entry.detail["trigger"] == "live")
        #expect(entry.detail["windowMin"] == "1")
        #expect(entry.detail["windowMax"] == "4")
        #expect(entry.detail["rowsBefore"] == "3")
    }

    /// A server mover reaches the client as an update whose orderSeq changed.
    /// The trail records both positions so it lines up with the server's
    /// `timeline live placement moved stored rows` entry.
    @Test func movedRowIsRecordedInClientDiagnostics() throws {
        let log = diagnosticsLog()
        let seed = try [1, 2, 3].map { try itemObject(id: "item-\($0)", order: $0) }
        var projection = V2SessionProjection(
            snapshot: try snapshot(items: seed),
            maximumItems: 100,
            diagnostics: log
        )
        try projection.apply(event(
            "timeline.item_updated",
            seq: 11,
            payload: ["item": itemObject(
                id: "item-2", order: 9, revision: 2, seq: 11
            )]
        ))
        let entry = try #require(
            diagnosticsEntries(log).first { $0.kind == "timeline.row.moved" }
        )
        #expect(entry.sessionID == "session")
        #expect(entry.detail["id"] == "item-2")
        #expect(entry.detail["oldOrder"] == "2")
        #expect(entry.detail["newOrder"] == "9")
        #expect(entry.detail["trigger"] == "live")
    }

    private func diagnosticsLog() -> ClientDiagnosticsLog {
        let suite = "SessionProjectionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: ClientDiagnosticsLog.enabledKey)
        return ClientDiagnosticsLog(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "aa-projection-diagnostics-\(UUID().uuidString)",
                    isDirectory: true
                ),
            defaults: defaults
        )
    }

    private func diagnosticsEntries(_ log: ClientDiagnosticsLog) -> [DiagnosticsEntry] {
        log.days().flatMap { log.entries(for: $0) }
    }
}
