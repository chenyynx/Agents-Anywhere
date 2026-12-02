import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct LocalPageCacheTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-page-cache-\(UUID().uuidString)", isDirectory: true)
    }

    private func timelinePage(_ rows: ClosedRange<Int>, hasMore: Bool = false) throws -> Data {
        var page = try fixtureObject("timeline")
        page["items"] = try rows.map { try itemObject(id: "item-\($0)", order: $0, seq: $0) }
        page["hasMore"] = hasMore
        return try JSONSerialization.data(withJSONObject: page)
    }

    private func seed(_ store: V2LocalStore, count: Int, hasMore: Bool = false,
                     hasNewerItems: Bool = false,
                     excludesAgentChildren: Bool? = nil) async throws {
        let http = TestHTTPTransport()
        let probe = repository(transport: http, localStore: store)
        var data = V2SessionData(snapshot: try snapshot(items: (1...count).map {
            try itemObject(id: "item-\($0)", order: $0, seq: $0)
        }, hasMore: hasMore, excludesAgentChildren: excludesAgentChildren))
        data.hasNewerItems = hasNewerItems
        await store.saveSession(V2SessionArchive(data: data, model: probe.session(id: "session")))
        probe.reset()
        await store.close(removing: false)
    }

    @Test func olderPagesComeFromDiskWithoutNetwork() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true), count: 600)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let repo = repository(transport: http, localStore: store)
        repo.updateConnectivity(.init(availability: .offline))
        let opening = try await repo.open(sessionId: "session")
        #expect(opening.items.map(\.orderSeq) == Array(301...600))
        #expect(opening.localOlderAvailable && opening.canLoadOlder)

        let first = try await repo.loadOlder(sessionId: "session")
        #expect(first.items.map(\.orderSeq) == Array(101...600))
        #expect(first.localOlderAvailable && first.canLoadOlder)

        let second = try await repo.loadOlder(sessionId: "session")
        #expect(second.items.map(\.orderSeq) == Array(1...600))
        #expect(!second.localOlderAvailable && !second.canLoadOlder)
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    /// A page edge inside a step run reads on until the run is whole
    /// (device 2026-12-03 b1933: the straddling group drew as its later half,
    /// then changed when the rest merged). One apply, no network.
    @Test func olderPageExtendsToTheStartOfAStepRun() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let seedStore = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport(), localStore: seedStore)
        let rows: [[String: Any]] = try (1...600).map { order in
            var row = try itemObject(id: "item-\(order)", order: order, seq: order)
            if order > 50 {
                // One long run of tool steps from 51 to 600.
                row["type"] = "tool"
                row.removeValue(forKey: "role")
                row["content"] = ["name": "Read", "kind": "tool", "text": "step \(order)"]
            }
            return row
        }
        let data = V2SessionData(snapshot: try snapshot(items: rows))
        await seedStore.saveSession(V2SessionArchive(data: data, model: probe.session(id: "session")))
        probe.reset()
        await seedStore.close(removing: false)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let repo = repository(transport: http, localStore: store)
        repo.updateConnectivity(.init(availability: .offline))
        let opening = try await repo.open(sessionId: "session")
        #expect(opening.items.map(\.orderSeq) == Array(301...600))

        // The plain page would be 101...300 (oldest row a tool step); the
        // run starts at 51, so the read continues to the assistant row at 50.
        let older = try await repo.loadOlder(sessionId: "session")
        #expect(older.items.first?.orderSeq == 1)
        #expect(older.items.last?.orderSeq == 600)
        #expect(V2TurnBoundary.edgeKeepsStepRunsWhole(older.items))
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    @Test func latestPagesComeFromDiskAfterTheWindowSlides() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true), count: 600)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        repo.updateConnectivity(.init(availability: .offline))
        _ = try await repo.open(sessionId: "session")

        let older = try await repo.loadOlder(sessionId: "session")
        // The opening window is 451...600, the disk page is the 200 rows
        // before it, and browsing keeps the whole merged window: the newer
        // half survives instead of being trimmed away.
        #expect(older.items.map(\.orderSeq) == Array(251...600))
        #expect(!older.hasNewerItems)

        let latest = try await repo.loadLatest(sessionId: "session")
        #expect(latest.items.map(\.orderSeq) == Array(451...600))
        #expect(!latest.hasNewerItems)
        #expect(latest.localOlderAvailable)
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    @Test func onlineLatestUsesTheLocalPageBeforeTheNetwork() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true), count: 600)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        // Online, not offline: a return-to-bottom must still prefer the local
        // latest page and only reconcile it in the background.
        _ = try await repo.open(sessionId: "session")
        _ = try await repo.loadOlder(sessionId: "session")

        let latest = try await repo.loadLatest(sessionId: "session")
        #expect(latest.items.map(\.orderSeq) == Array(451...600))
        #expect(!latest.hasNewerItems)
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    /// A disk page carrying two rows at one `orderSeq` predates a server order
    /// repair (the Server keys order uniquely). Scrolling is where those rows
    /// resurface after the opening repair, so the page must come from the
    /// Server instead of serving the stale order (device 2026-11-25
    /// 01:30:31/32/36, sess_2zXT-XtoWdsJrA).
    @Test func aLocalPageWithDuplicateOrdersFallsBackToTheServer() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport(), localStore: store)
        var items: [[String: Any]] = []
        for order in 1...600 {
            // item 11 shares item 10's order: a stale local copy.
            items.append(try itemObject(id: "item-\(order)",
                                        order: order == 11 ? 10 : order,
                                        seq: order))
        }
        var data = V2SessionData(snapshot: try snapshot(items: items))
        await store.saveSession(V2SessionArchive(
            data: data, model: probe.session(id: "session")))
        probe.reset()
        await store.close(removing: false)

        let http = TestHTTPTransport()
        var timelineReads = 0
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else {
                return try http.defaultResponse(call)
            }
            timelineReads += 1
            return try timelinePage(1...100)
        }
        let reopened = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let repo = repository(transport: http, localStore: reopened)
        _ = try await repo.open(sessionId: "session")
        let first = try await repo.loadOlder(sessionId: "session")
        #expect(first.items.map(\.orderSeq) == Array(101...600))
        #expect(timelineReads == 0, "a clean disk page must not pay the network")
        let second = try await repo.loadOlder(sessionId: "session")
        #expect(timelineReads == 1, "a duplicate disk page must read the Server")
        #expect(!TimelineDiagnostics.hasDuplicateOrder(items: second.items))

        repo.reset(); await reopened.close(removing: true)
    }

    @Test func aStaleLocalLatestPageReconcilesInTheBackground() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)

        let http = TestHTTPTransport()
        let gate = TestGate()
        let latestPage = try timelinePage(451...600, hasMore: true)
        var latestStarted = false
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            latestStarted = true
            await gate.wait()
            return latestPage
        }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        defer { gate.release(); repo.reset() }

        _ = try await repo.load(sessionId: "session")
        _ = try await repo.loadOlder(sessionId: "session")
        let latest = try await repo.loadLatest(sessionId: "session")
        // The local page is on screen immediately, but its saved tail is
        // incomplete; the newer prompt stays until the network page lands.
        #expect(latest.items.map(\.orderSeq) == Array(451...600))
        #expect(latest.hasNewerItems)
        try await eventually { latestStarted }
        gate.release()
        try await eventually { repo.cached(sessionId: "session")?.hasNewerItems == false }
        repo.reset(); await store.close(removing: true)
    }

    /// The 2026-11-01 incident end to end: the echo of a sent message sits
    /// beyond a stale window, so the projection refuses it. The pending bubble
    /// must not be confirmed while the row is missing; the deferred-row fill
    /// then opens the window and both the echo and the bubble settle.
    @Test func aDeferredEchoWaitsForTheLatestFillBeforeConfirming() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)

        let http = TestHTTPTransport()
        let gate = TestGate()
        // The page must carry the echo's clientMessageId: that is what retires
        // the pending bubble once the row is present.
        var page = try fixtureObject("timeline")
        var pageItems = try (451...600).map {
            try itemObject(id: "item-\($0)", order: $0, seq: $0)
        }
        pageItems.append(try itemObject(id: "item-601", order: 601, seq: 601,
                                        text: "hi", clientID: "client"))
        page["items"] = pageItems
        page["hasMore"] = true
        let latestPage = try JSONSerialization.data(withJSONObject: page)
        var latestStarted = false
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            latestStarted = true
            await gate.wait()
            return latestPage
        }
        let realtime = TestRealtimeAPI()
        realtime.onRecover = {
            V2EventRecoveryResponse(events: [], nextCursor: "seq:1000",
                                    snapshotRequired: false, serverTime: "")
        }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, realtime: realtime, policy: policy, localStore: store)
        defer { gate.release(); repo.reset() }

        // Restore the cached window with its newer flag but do not open: the
        // fill caused by the deferred echo is the only latest read here.
        _ = try await repo.load(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.hasNewerItems == true)

        let model = repo.session(id: "session")
        let connection = Task { await model.connect() }
        defer { connection.cancel() }
        try await eventually { model.connection == .connected }
        model.stage(V2PendingMessage(id: "client", content: "hi", attachmentIDs: []))
        // Production reaches the echo with the write already accepted.
        model.pendingMessages.first?.update(.accepted)

        realtime.yield(try event("timeline.item_created", seq: 1001, payload: [
            "item": itemObject(id: "item-601", order: 601, seq: 1001,
                               text: "hi", clientID: "client")]))
        try await eventually { latestStarted }

        // The echo is deferred: no confirmation, no row, and the window still
        // reports that it is behind. The count assertion is what makes a
        // premature confirmation (the pre-fix behaviour) fail loudly instead
        // of reading as "first?.delivery == nil".
        #expect(model.pendingMessages.count == 1)
        #expect(model.pendingMessages.first?.delivery != V2PendingMessage.Delivery.confirmed)
        #expect(!model.timeline.contains { $0.value.id == "item-601" })
        #expect(model.hasNewerItems)

        gate.release()
        try await eventually { model.pendingMessages.isEmpty }
        #expect(model.timeline.contains { $0.value.id == "item-601" })
        #expect(!model.hasNewerItems)

        repo.reset(); await store.close(removing: true)
    }

    /// The send path's guarantee: an authoritative read must not be answered
    /// from the stale local page even when that page reaches the held window's
    /// end. Without it, a send made from a stale window kept the transcript
    /// behind until a background read happened to land.
    @Test func authoritativeLatestSkipsTheStaleLocalPage() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)

        let http = TestHTTPTransport()
        let latestPage = try timelinePage(501...700, hasMore: true)
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            return latestPage
        }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        defer { repo.reset() }

        _ = try await repo.load(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.hasNewerItems == true)

        let latest = try await repo.loadLatest(sessionId: "session", authoritative: true)
        #expect(http.count("timeline") == 1)
        #expect(latest.items.last?.orderSeq == 700)
        #expect(!latest.hasNewerItems)

        repo.reset(); await store.close(removing: true)
    }

    /// A history page served from the archive can carry a step the server has
    /// already finished. The disk page must not win when it holds an active
    /// status: the repository reads the server's page for that range and the
    /// settled row replaces it (device 2026-11-01: a step spun forever).
    @Test func anArchivedActiveRowIsRefreshedFromTheServerOnHistoryPaging() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let http = TestHTTPTransport()
        let seedStore = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        do {
            let seedRepo = repository(transport: TestHTTPTransport(), localStore: seedStore)
            var items = try (1...600).map { try itemObject(id: "item-\($0)", order: $0) }
            var active = try itemObject(id: "item-200", order: 200)
            active["status"] = "running"
            items[199] = active
            let data = V2SessionData(snapshot: try snapshot(items: items, hasMore: true))
            await seedStore.saveSession(V2SessionArchive(data: data,
                                                         model: seedRepo.session(id: "session")))
            seedRepo.reset()
            await seedStore.close(removing: false)
        }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)

        var page = try fixtureObject("timeline")
        var pageItems = try (101...300).map { try itemObject(id: "item-\($0)", order: $0) }
        var settled = try itemObject(id: "item-200", order: 200)
        settled["status"] = "done"
        pageItems[99] = settled
        page["items"] = pageItems
        page["hasMore"] = true
        let pageData = try JSONSerialization.data(withJSONObject: page)
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            return pageData
        }

        let repo = repository(transport: http, localStore: store)
        defer { repo.reset() }
        _ = try await repo.load(sessionId: "session")
        let older = try await repo.loadOlder(sessionId: "session")
        #expect(http.count("timeline") == 1)
        #expect(older.items.first { $0.id == "item-200" }?.status == .done)

        repo.reset(); await store.close(removing: true)
    }

    /// The row store keeps session metadata when it evicts rows. Opening such
    /// a session must not treat the empty shell as a window behind the server
    /// (every live row would be deferred), and it must not download the full
    /// newest page: the 2026-11-01 device session measured 11 MB for 200 rows,
    /// which took tens of seconds on the phone's link. The byte-bounded
    /// snapshot is the opening read instead.
    @Test func anEvictedWindowOpensFromTheBoundedSnapshot() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)

        // Evict every row the way the cache limit does; the saved metadata
        // (cursor, newer flag, state) stays.
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        await store.trimCache(to: 0)

        let http = TestHTTPTransport()
        let repo = repository(transport: http, localStore: store)
        defer { repo.reset() }

        let restored = try await repo.load(sessionId: "session")
        #expect(restored.items.isEmpty)
        #expect(!restored.hasNewerItems)

        let opened = try await repo.open(sessionId: "session")
        #expect(http.count("snapshot") == 1)
        #expect(http.count("timeline") == 0)
        #expect(!opened.items.isEmpty)
        #expect(!opened.hasNewerItems)

        repo.reset(); await store.close(removing: true)
    }

    /// An empty restored window has no self-heal trigger left (the saved newer
    /// flag is cleared and there is no row to page from), so a failed opening
    /// read must be picked up by the connection lifecycle: the entry is marked
    /// for a snapshot and the next connection hydrates it. Otherwise an
    /// offline open stays an empty transcript after the network returns.
    @Test func anEvictedWindowRecoversWhenConnectivityReturns() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        await store.trimCache(to: 0)

        let http = TestHTTPTransport()
        let realtime = TestRealtimeAPI()
        realtime.onRecover = {
            V2EventRecoveryResponse(events: [], nextCursor: "seq:1000",
                                    snapshotRequired: false, serverTime: "")
        }
        let repo = repository(transport: http, realtime: realtime, localStore: store)
        defer { repo.reset() }

        // The chat page observes for its whole visit; the connection itself
        // only starts once the network is usable.
        repo.updateConnectivity(.init(availability: .offline))
        let observation = repo.observe(sessionId: "session")
        let consumer = Task { for await _ in observation {} }
        defer { consumer.cancel() }

        var offline = false
        do { _ = try await repo.open(sessionId: "session") } catch { offline = true }
        #expect(offline)
        #expect(repo.cached(sessionId: "session")?.items.isEmpty == true)
        #expect(http.calls.isEmpty)

        repo.updateConnectivity(.init(availability: .online))
        try await eventually { repo.cached(sessionId: "session")?.items.isEmpty == false }
        #expect(http.count("snapshot") == 1)

        repo.reset(); await store.close(removing: true)
    }

    /// A latest read on the wire owns the newest side: the observed
    /// lifecycle's fill and a bottom return must not start a second page.
    @Test func aLatestReadInFlightIsNotDuplicatedByTheFill() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        // JSON-only store: the row store cannot answer a latest page, so the
        // read below takes the direct network path that sets the in-flight
        // marker.
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        do {
            let seedRepo = repository(transport: TestHTTPTransport(), localStore: store)
            var data = V2SessionData(snapshot: try snapshot(items: [
                try itemObject(id: "reply-1", order: 1, seq: 1),
            ], hasMore: true))
            data.hasNewerItems = true
            await store.saveSession(V2SessionArchive(data: data, model: seedRepo.session(id: "session")))
            seedRepo.reset()
            await store.close(removing: false)
        }
        let reopened = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        let http = TestHTTPTransport()
        let gate = TestGate()
        var reads = 0
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            reads += 1
            await gate.wait()
            return try timelinePage(1...5)
        }
        let repo = repository(transport: http, localStore: reopened)
        defer { gate.release(); repo.reset() }
        _ = try await repo.load(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.hasNewerItems == true)

        let read = Task { _ = try? await repo.loadLatest(sessionId: "session") }
        defer { read.cancel() }
        try await eventually { reads == 1 }

        // The page starts observing and returns to the bottom while the read
        // is still blocked.
        let observation = repo.observe(sessionId: "session")
        let consumer = Task { for await _ in observation {} }
        defer { consumer.cancel() }
        repo.followLatest(sessionId: "session")
        try await Task.sleep(for: .milliseconds(50))
        #expect(reads == 1)

        gate.release()
        await read.value
        #expect(reads == 1)

        repo.reset(); await reopened.close(removing: true)
    }

    /// The fill belongs to the observed lifecycle: a session nobody watches
    /// must not poll a multi-megabyte newest page.
    @Test func anUnobservedWindowDoesNotStartTheFill() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        do {
            let seedRepo = repository(transport: TestHTTPTransport(), localStore: store)
            var data = V2SessionData(snapshot: try snapshot(items: [
                try itemObject(id: "reply-1", order: 1, seq: 1),
            ], hasMore: true))
            data.hasNewerItems = true
            await store.saveSession(V2SessionArchive(data: data, model: seedRepo.session(id: "session")))
            seedRepo.reset()
            await store.close(removing: false)
        }
        let reopened = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        let http = TestHTTPTransport()
        let repo = repository(transport: http, localStore: reopened)
        defer { repo.reset() }

        _ = try await repo.load(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.hasNewerItems == true)
        repo.followLatest(sessionId: "session")
        // Generous window: the fill's own debounce is short, but a busy test
        // process can delay its task past a tighter sleep.
        try await Task.sleep(for: .milliseconds(500))
        #expect(http.count("timeline") == 0)

        // Positive control in the same setup: the fill does run once the page
        // observes the session, so the assertion above is not vacuous.
        let observation = repo.observe(sessionId: "session")
        let consumer = Task { for await _ in observation {} }
        defer { consumer.cancel() }
        try await eventually { http.count("timeline") >= 1 }

        repo.reset(); await reopened.close(removing: true)
    }

    /// A stale window is healed on resume for an observed session even when no
    /// opening or bottom trigger runs (the app was only backgrounded).
    @Test func resumeFillsAStaleWindowForAnObservedSession() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, hasNewerItems: true)

        let http = TestHTTPTransport()
        let latestPage = try timelinePage(501...700, hasMore: true)
        var serveLatest = false
        http.respond = { call in
            guard call.path.hasSuffix("timeline") else { return try http.defaultResponse(call) }
            guard serveLatest else { throw URLError(.notConnectedToInternet) }
            return latestPage
        }
        let realtime = TestRealtimeAPI()
        realtime.onRecover = {
            V2EventRecoveryResponse(events: [], nextCursor: "seq:1000",
                                    snapshotRequired: false, serverTime: "")
        }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, realtime: realtime, policy: policy, localStore: store)
        defer { repo.reset() }

        _ = try await repo.load(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.hasNewerItems == true)
        let model = repo.session(id: "session")
        let connection = Task { await model.connect() }
        defer { connection.cancel() }
        try await eventually { model.connection == .connected }

        // Suspend cancels the observed fill; resume must schedule it again and
        // the now-working read must clear the window.
        repo.suspend()
        let before = http.count("timeline")
        serveLatest = true
        repo.resume()
        try await eventually {
            http.count("timeline") > before
                && repo.cached(sessionId: "session")?.hasNewerItems == false
        }
        #expect(repo.cached(sessionId: "session")?.items.last?.orderSeq == 700)

        repo.reset(); await store.close(removing: true)
    }

    @Test func historyAnchorKeepsTheReaderInsideTheWindow() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true), count: 600)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        repo.updateConnectivity(.init(availability: .offline))
        _ = try await repo.open(sessionId: "session")

        let older = try await repo.loadOlder(sessionId: "session", anchorOrderSeq: 500)
        // Browsing history keeps both sides of the reader: the idle ceiling no
        // longer drops the newer half around an anchor (b744).
        #expect(older.items.map(\.orderSeq) == Array(251...600))
        #expect(older.items.contains { $0.orderSeq == 500 })
        #expect(!older.hasNewerItems)
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    @Test func localLatestPreservesTheMainOnlyWindowFlag() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        try await seed(V2LocalStore(directory: url, timelineDatabaseEnabled: true),
                       count: 600, excludesAgentChildren: true)

        let http = TestHTTPTransport()
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        var policy = V2SessionCachePolicy()
        policy.maximumTimelineItems = 150
        let repo = repository(transport: http, policy: policy, localStore: store)
        repo.updateConnectivity(.init(availability: .offline))
        _ = try await repo.open(sessionId: "session")
        _ = try await repo.loadOlder(sessionId: "session")
        _ = try await repo.loadLatest(sessionId: "session")
        #expect(repo.cached(sessionId: "session")?.windowExcludesAgentChildren == true)
        #expect(http.calls.isEmpty)

        repo.reset(); await store.close(removing: true)
    }
}
