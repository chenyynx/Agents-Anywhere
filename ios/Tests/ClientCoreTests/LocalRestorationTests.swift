import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct LocalRestorationTests {
    private func location() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("aa-local-tests-" + UUID().uuidString) }
    private func databasePath(_ directory: URL) -> String {
        directory.appendingPathComponent("timeline.sqlite").path
    }
    private func repo(_ http: TestHTTPTransport, local: V2LocalStore) -> V2SessionRepository {
        let runtime = V2RuntimeAPI(transport: http)
        return .init(scope: .init(serverURL: URL(string: "https://example.test")!, accountID: "account"),
            detail: .init(sessionAPI: V2SessionAPI(transport: http), runtimeAPI: runtime, realtimeAPI: TestRealtimeAPI()),
            interactions: .init(runtimeAPI: runtime), localStore: local)
    }
    @Test func launchIdentityAndNavigationAreBoundToServerAccountAndCredential() throws {
        let name = "aa-restoration-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!; defer { defaults.removePersistentDomain(forName: name) }
        let store = V2RestorationStore(defaults: defaults)
        let server = URL(string: "https://example.test")!
        let profile: AuthMe = try fixture("profile")
        let scope = V2ClientScope(serverURL: server, accountID: profile.userId)
        store.save(profile: profile, server: server, token: "first-token")
        store.save(selection: .session("last-session"), in: scope)
        #expect(store.profile(server: server, token: "first-token")?.userId == profile.userId)
        #expect(store.profile(server: server, token: "different-token") == nil)
        #expect(store.profile(server: URL(string: "https://other.test")!, token: "first-token") == nil)
        #expect(store.selection(in: scope) == .session("last-session"))
        #expect(store.selection(in: .init(serverURL: server, accountID: "different")) == .newSession)
        store.clear(scope: scope)
        #expect(store.profile(server: server, token: "first-token") == nil)
        #expect(store.selection(in: scope) == .newSession)
    }
    @Test func coldOfflineLaunchReadsMessagesAndDraftWithoutAnyNetworkOrLivePermissions() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: store)
        _ = try await first.load(sessionId: "session")
        first.session(id: "session").draft = "离线草稿"
        await first.flushCache(); first.reset()
        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline))
        let value = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        #expect(http.calls.isEmpty && value.items.first?.displayText == "Hello")
        #expect(model.draft == "离线草稿" && !model.runtime.isFresh && !model.canSend)
        let chat = SessionChatModel(session: model, repository: restored, attachments: .init(attachmentAPI: V2AttachmentAPI(transport: http)))
        #expect(!chat.isOpeningPrepared && chat.timeline.rows.isEmpty)
        await chat.prepareOpening()
        #expect(chat.isOpeningReady && chat.timeline.rows.count == 1)
        #expect(http.calls.isEmpty)
        #expect(chat.headerStatus == .networkOffline)
        restored.reset(); await store.close(removing: true)
    }
    @Test func openingLargeDiskCacheOfflineKeepsTheWindow() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url)
        let http = TestHTTPTransport()
        let first = repo(http, local: store)
        let data = V2SessionData(snapshot: try snapshot(items: (1...300).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        let session = first.session(id: "session")
        session.draft = "Keep my draft"
        await store.saveSession(V2SessionArchive(data: data, model: session))
        let restored = repo(http, local: store)
        restored.updateConnectivity(.init(availability: .offline))
        let opening = try await restored.open(sessionId: "session")
        #expect(opening.items.map(\.orderSeq) == Array(1...300))
        #expect(!opening.hasOlderItems && !opening.localOlderAvailable
            && !opening.hasNewerItems && http.calls.isEmpty)
        #expect(restored.session(id: "session").draft == "Keep my draft")
        restored.reset(); first.reset(); await store.close(removing: true)
    }
    /// The disk opening stays bounded (newest 3000 rows / 64 MB) while the
    /// in-session ceiling is far above it: paging never trims, so the live
    /// safety ceiling must never be the thing that cuts an opening
    /// (2026-12-03).
    @Test func productOpeningWindowStaysBoundedBelowTheLiveCeiling() {
        let policy = V2SessionCachePolicy()
        #expect(policy.openingWindow == 3000)
        #expect(policy.openingByteBudget == 64 * 1024 * 1024)
        #expect(policy.maximumSessions == 10)
        #expect(policy.maximumTimelineItems > policy.openingWindow)
    }

    @Test func dbRestoreReadsTheOpeningWindowAndReportsLocalOlder() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        let first = repo(http, local: store)
        // One page older than the opening window, whatever that window is.
        let seeded = V2SessionCachePolicy.defaultOpeningWindow + 200
        let data = V2SessionData(snapshot: try snapshot(items: (1...seeded).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        let session = first.session(id: "session")
        session.draft = "db draft"
        await store.saveSession(V2SessionArchive(data: data, model: session))
        await store.close(removing: false)
        first.reset()

        let reopenedStore = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let restored = repo(http, local: reopenedStore)
        restored.updateConnectivity(.init(availability: .offline))
        let opening = try await restored.open(sessionId: "session")
        #expect(opening.items.map(\.orderSeq) == Array(201...seeded))
        #expect(opening.localOlderAvailable && opening.canLoadOlder)
        #expect(restored.session(id: "session").draft == "db draft")
        #expect(http.calls.isEmpty)
        restored.reset(); await reopenedStore.close(removing: true)
    }

    @Test func dbRestoreFallsBackToJSONAndImportsIt() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        let first = repo(TestHTTPTransport(), local: store)
        let seeded = V2SessionCachePolicy.defaultOpeningWindow + 100
        let data = V2SessionData(snapshot: try snapshot(items: (1...seeded).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        await store.saveSession(V2SessionArchive(data: data, model: first.session(id: "session")))
        await store.close(removing: false)
        first.reset()
        #expect(!FileManager.default.fileExists(atPath: databasePath(url)))

        let reopened = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        let restored = repo(http, local: reopened)
        restored.updateConnectivity(.init(availability: .offline))
        let opening = try await restored.open(sessionId: "session")
        #expect(opening.items.map(\.orderSeq) == Array(101...seeded))
        #expect(opening.localOlderAvailable)
        #expect(http.calls.isEmpty)
        restored.reset(); await reopened.close(removing: false)

        let database = try TimelineDatabase(path: databasePath(url))
        defer { try? database.close() }
        #expect(try database.rowCount(sessionID: "session") == seeded)
    }

    @Test func newerJSONBeatsAStaleDatabaseRow() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport())
        let data = V2SessionData(snapshot: try snapshot(items: (1...5).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        let session = probe.session(id: "session")
        session.draft = "old"
        await store.saveSession(V2SessionArchive(data: data, model: session))
        await store.close(removing: false)

        session.draft = "new"
        let jsonOnly = V2LocalStore(directory: url, timelineDatabaseEnabled: false)
        await jsonOnly.saveSession(V2SessionArchive(data: data, model: session))
        await jsonOnly.close(removing: false)
        let jsonFile = try #require(try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("session-") })
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(30)],
            ofItemAtPath: jsonFile.path)

        let reopened = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let restored = await reopened.restoreSession("session")
        #expect(restored?.archive.draft == "new")
        await reopened.close(removing: true)
        probe.reset()
    }

    @Test func closedStoreRefusesLateWrites() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport())
        let data = V2SessionData(snapshot: try snapshot(items: [try itemObject()]))
        let archive = V2SessionArchive(data: data, model: probe.session(id: "session"))
        await store.close(removing: true)
        await store.saveSession(archive)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        probe.reset()
    }

    @Test func corruptionEvictionAndSignedOutWritesDoNotTrapTheReader() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, maximumSessions: 1)
        let http = TestHTTPTransport(); let first = repo(http, local: store)
        let data = try await first.load(sessionId: "session")
        let archive = V2SessionArchive(data: data, model: first.session(id: "session"))
        await store.saveSession(archive)
        await store.removeSession("session"); await store.saveSession(archive)
        #expect(await store.session("session") == nil)
        await store.close(removing: true); await store.saveSession(archive)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: url.appendingPathComponent("dashboard.json"))
        let other = V2LocalStore(directory: url)
        #expect(await other.dashboard() == nil)
        first.reset()
    }
    @Test func restoredPendingSendIsUncertainAndEchoReconcilesWithoutReplay() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        first.session(id: "session").stage(.init(id: "client", content: "pending", attachmentIDs: []))
        await first.flushCache(); first.reset()
        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        guard case .uncertain = model.pendingMessages.first?.delivery else { Issue.record("An interrupted send must be uncertain"); return }
        model.confirmEcho(try decode(itemObject(clientID: "client"), as: V2TimelineItem.self))
        #expect(model.pendingMessages.isEmpty && http.calls.isEmpty)
        restored.reset()
    }
    @Test func restoredSteerPendingKeepsItsWaitingFace() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        let pending = V2PendingMessage(id: "client", content: "steer", attachmentIDs: [])
        pending.isSteer = true
        first.session(id: "session").stage(pending)
        await first.flushCache(); first.reset()

        let restored = repo(TestHTTPTransport(), local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        // The dashed waiting face and the steer status copy both read this
        // flag, so an interrupted steer must not come back as a plain send.
        #expect(restored.session(id: "session").pendingMessages.first?.isSteer == true)
        restored.reset()
    }

    @Test func restoredQueueReArmsWhatWasWaitingAndDemotesWhatWasInFlight() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        let session = first.session(id: "session")
        session.draft = "still waiting"
        let waiting = try #require(session.enqueueDraft())
        session.draft = "on the wire"
        let flying = try #require(session.enqueueDraft())
        // Simulate a send that left the client but whose echo never landed.
        flying.update(.awaitingEcho)
        await first.flushCache(); first.reset()

        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        // A never-sent message is safe to re-arm and waits its turn.
        #expect(model.sendQueue.items.map(\.id) == [waiting.id])
        #expect(model.sendQueue.head?.state == .queued)
        #expect(model.sendQueue.head?.isUploadComplete == true)
        // The in-flight one may already have reached the server, so it is
        // demoted to an uncertain pending and never re-sent automatically.
        guard case .uncertain = model.pendingMessages.first?.delivery else {
            Issue.record("An in-flight queued message must restore as an uncertain pending"); return
        }
        #expect(model.pendingMessages.first?.id == flying.id)
        // Zero replay: restoring a queue issues no send.
        #expect(http.calls.isEmpty)
        restored.reset()
    }

    @Test func restoredInFlightQueueDoesNotDuplicateItsStagedPending() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        let session = first.session(id: "session")
        session.draft = "on the wire"
        let flying = try #require(session.enqueueDraft())
        // The drain's shape: the queue row is awaiting its echo and the same
        // id owns the normal pending bubble.
        session.stage(.init(id: flying.id, content: flying.content,
                            attachmentIDs: flying.attachmentIDs))
        flying.update(.awaitingEcho)
        await first.flushCache(); first.reset()

        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        // The pending owns the durable copy; the queue row must not restore a
        // second bubble with the same id.
        #expect(model.sendQueue.isEmpty)
        #expect(model.pendingMessages.filter { $0.id == flying.id }.count == 1)
        guard case .uncertain = model.pendingMessages.first?.delivery else {
            Issue.record("An in-flight queued message must restore as one uncertain pending"); return
        }
        #expect(http.calls.isEmpty)
        restored.reset()
    }

    @Test func restoredQueuedAttachmentKeepsItsUploadedReference() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        let session = first.session(id: "session")
        session.composer.attachments = [ChatAttachment(id: "local-1", name: "note.txt", data: Data([1]), mediaType: "text/plain")]
        let item = try #require(session.enqueueDraft())
        let uploaded: V2AttachmentUploadResponse = try fixture("upload")
        let reference = try #require(uploaded.attachments.first)
        session.bindQueueUpload(itemID: item.id, localID: "local-1", file: reference)
        await first.flushCache(); first.reset()

        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        #expect(model.sendQueue.count == 1)
        // The uploaded bytes travel as their reference; nothing is re-uploaded
        // and nothing is sent on restore.
        #expect(model.sendQueue.head?.attachmentIDs == [reference.fileId])
        #expect(model.sendQueue.head?.isUploadComplete == true)
        #expect(http.calls.isEmpty)
        restored.reset()
    }

    /// PendingSendStack (default on): a message queued offline has not
    /// uploaded its attachments yet and never left the client, so a relaunch
    /// re-arms it as queued (with its local bytes) instead of demoting it to
    /// an uncertain record that would block a re-send.
    @Test func restoredOfflineQueuedAttachmentStaysQueuedBeforeItsUpload() async throws {
        try #require(PendingSendStack.enabled)
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let first = repo(TestHTTPTransport(), local: local)
        _ = try await first.load(sessionId: "session")
        let session = first.session(id: "session")
        session.composer.attachments = [ChatAttachment(id: "local-1", name: "note.txt", data: Data([1]), mediaType: "text/plain")]
        let item = try #require(session.enqueueDraft())
        #expect(!item.isUploadComplete)
        await first.flushCache(); first.reset()

        let http = TestHTTPTransport(); let restored = repo(http, local: V2LocalStore(directory: url))
        restored.updateConnectivity(.init(availability: .offline)); _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        #expect(model.sendQueue.items.map(\.id) == [item.id])
        #expect(model.sendQueue.head?.state == .queued)
        #expect(model.sendQueue.head?.isUploadComplete == false)
        #expect(model.sendQueue.head?.attachments.first?.data == Data([1]))
        #expect(model.pendingMessages.isEmpty)
        #expect(http.calls.isEmpty)
        restored.reset()
    }

    @Test func restoredDashboardStaysReadableUntilTheCompleteInventoryReplacesIt() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let local = V2LocalStore(directory: url); let http = TestHTTPTransport()
        let service = V2DashboardService(connectorAPI: V2ConnectorAPI(transport: http), projectAPI: .init(transport: http),
            sessionAPI: V2SessionAPI(transport: http), realtimeAPI: TestRealtimeAPI())
        let original = V2DashboardRepository(service: service, localStore: local)
        original.apply(try fixture("dashboard")); await original.flushCache(); original.invalidate()
        let restored = V2DashboardRepository(service: service, localStore: V2LocalStore(directory: url))
        await restored.restoreCache()
        #expect(restored.hasLoaded && !restored.isFresh && !restored.canWrite && !restored.sessions.isEmpty)
        var next = try fixtureObject("dashboard")
        next["sessions"] = []
        restored.apply(try decode(next))
        #expect(restored.isFresh && restored.sessions.isEmpty)
        restored.invalidate()
    }
    @Test func localCreationOpensImmediatelyAndBindsTheSameBubbleAndAttachmentToServerID() async throws {
        let http = TestHTTPTransport(); let local = V2LocalStore(directory: location())
        let store = repo(http, local: local)
        let project = try fixture("project", as: V2ProjectResponse.self).project
        let runtime: V2DeviceRuntime = try fixture("runtime")
        let file = ChatAttachment(id: "local-image", name: "photo.png", data: Data([1]), mediaType: "image/png", previewData: Data([2]))
        let submission = NewSessionSubmission(project: project, runtime: runtime, text: "看看这个", attachments: [file])
        store.stageCreation(submission)
        let staged = store.session(id: submission.session.id)
        let observation = Task { for await _ in store.observe(sessionId: submission.session.id) { if Task.isCancelled { return } } }
        await Task.yield()
        #expect(http.calls.isEmpty)
        var response: V2SessionCreateResponse = try fixture("session")
        response.attachments = [.init(fileId: "remote-image", name: "photo.png", mediaType: "image/png", size: 1, sha256: "sha")]
        store.bindCreation(submission, response: response)
        let model = store.session(id: "session")
        // The bind renames the staged entry in place: the page mounted on the
        // local id keeps this model object and its view identity, so nothing
        // re-mounts (pp 2026-11-15: the send's entrance replayed twice).
        #expect(model === staged)
        #expect(model.presentationKey == submission.session.id)
        #expect(model.pendingMessages.first === submission.pending)
        #expect(model.pendingMessages.first?.attachmentIDs == ["remote-image"])
        #expect(model.attachmentPreviews.resolve(submission.pending.attachments.map(\.content), clientID: submission.pending.id).first?.previewData == Data([2]))
        #expect(!store.cachedSessionIDs.contains(submission.session.id))
        observation.cancel(); await observation.value
        store.reset(); await local.close(removing: true)
    }

    /// The creation handoff renames the staged entry instead of replacing it,
    /// and the retired local id keeps resolving to the live entry. The chat
    /// page keys its identity on `presentationKey`, which the rename never
    /// touches, so binding the server id cannot re-mount the page — the
    /// re-mount is what replayed the send's entrance (pp 2026-11-15).
    @Test func bindingACreationRenamesTheStagedSessionInPlace() async throws {
        let http = TestHTTPTransport(); let local = V2LocalStore(directory: location())
        let store = repo(http, local: local)
        let project = try fixture("project", as: V2ProjectResponse.self).project
        let runtime: V2DeviceRuntime = try fixture("runtime")
        let submission = NewSessionSubmission(project: project, runtime: runtime, text: "第一条", attachments: [])
        store.stageCreation(submission)
        let staged = store.session(id: submission.session.id)
        #expect(staged.presentationKey == submission.session.id)
        let response: V2SessionCreateResponse = try fixture("session")
        store.bindCreation(submission, response: response)

        // Same object under the server key; the view identity never moves.
        #expect(store.session(id: "session") === staged)
        #expect(staged.id == "session")
        #expect(staged.presentationKey == submission.session.id)
        #expect(staged.pendingMessages.first === submission.pending)
        // A late holder of the creation id (a subscription, a closure built at
        // model init) lands on the live entry, not on a fresh empty one.
        #expect(store.session(id: submission.session.id) === staged)
        #expect(store.cached(sessionId: submission.session.id)?.session.id == "session")
        #expect(!store.cachedSessionIDs.contains(submission.session.id))
        // Reads still name the server session on the wire, and nothing after
        // the bind ever asks the server for the retired creation id.
        _ = try await store.loadSubAgentChildren(
            sessionId: submission.session.id, parentItemId: "call_1", limit: 5)
        #expect(http.calls.contains { $0.path == "/sessions/session/timeline" })
        #expect(!http.calls.contains { $0.path.contains("local") })
        store.reset(); await local.close(removing: true)
    }

    /// A relaunch used to have no runtime state until the first live read, so
    /// the finished turn's footer waited for that sync (~1.7 s on pp's
    /// 2026-11-24 launch). The last state now rides the same archive as the
    /// rows; it is restored as cached, never fresh, so the footer's coverage
    /// rule still has to accept it.
    @Test func coldLaunchRestoresTheRuntimeStateWithoutMarkingItFresh() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url)
        let first = repo(TestHTTPTransport(), local: store)
        _ = try await first.load(sessionId: "session")
        // Any durable change writes the archive; the draft only forces one.
        first.session(id: "session").draft = "state check"
        await first.flushCache(); first.reset()
        let restored = repo(TestHTTPTransport(), local: store)
        restored.updateConnectivity(.init(availability: .offline))
        _ = try await restored.load(sessionId: "session")
        let model = restored.session(id: "session")
        #expect(model.runtime.state?.updatedSeq == 10)
        #expect(model.runtime.state?.status == .idle)
        #expect(!model.runtime.isFresh)
        restored.reset(); await store.close(removing: true)
    }

    /// A window restored from rows without a state (the archive was evicted,
    /// or written before the state field existed) used to hold the finished
    /// turn's footer until the socket's recovery — ~1 s after the rows were on
    /// screen (pp 2026-11-24 07:32:56: rows +225 ms, state +1.08 s). The open
    /// reads the state itself; applying it must not mark the session fresh, so
    /// the footer's coverage rule still decides.
    @Test func openingAWindowWithoutStateReadsTheRuntimeStateBesideIt() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url)
        let first = repo(TestHTTPTransport(), local: store)
        _ = try await first.load(sessionId: "session")
        let data = V2SessionData(snapshot: try snapshot(items: [try itemObject()]))
        var archive = V2SessionArchive(data: data, model: first.session(id: "session"))
        archive.state = nil
        await store.saveSession(archive)
        first.reset()
        let http = TestHTTPTransport()
        let restored = repo(http, local: store)
        _ = try await restored.open(sessionId: "session")
        let model = restored.session(id: "session")
        try await eventually { model.runtime.state != nil }
        #expect(model.runtime.state?.updatedSeq == 10)
        #expect(!model.runtime.isFresh)
        #expect(!model.canSend)
        #expect(http.calls.contains { $0.path.hasSuffix("/state") })
        restored.reset(); await store.close(removing: true)
    }

    /// The prefetch is a footer aid, not a live read: offline the last known
    /// layout wins (no request), and a local creation has no server state yet.
    @Test func theRuntimeStatePrefetchStaysOfflineAndOffLocalCreations() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url)
        let first = repo(TestHTTPTransport(), local: store)
        _ = try await first.load(sessionId: "session")
        let data = V2SessionData(snapshot: try snapshot(items: [try itemObject()]))
        var archive = V2SessionArchive(data: data, model: first.session(id: "session"))
        archive.state = nil
        await store.saveSession(archive)
        first.reset()
        let http = TestHTTPTransport()
        let restored = repo(http, local: store)
        restored.updateConnectivity(.init(availability: .offline))
        _ = try await restored.open(sessionId: "session")
        #expect(restored.session(id: "session").runtime.state == nil)
        #expect(!http.calls.contains { $0.path.hasSuffix("/state") })

        let local = V2LocalStore(directory: location())
        let created = repo(http, local: local)
        let project = try fixture("project", as: V2ProjectResponse.self).project
        let runtime: V2DeviceRuntime = try fixture("runtime")
        let submission = NewSessionSubmission(project: project, runtime: runtime,
                                              text: "新会话", attachments: [])
        created.stageCreation(submission)
        _ = try? await created.open(sessionId: submission.session.id)
        #expect(!http.calls.contains { $0.path.hasSuffix("/state") })
        created.reset(); await local.close(removing: true)
        restored.reset(); await store.close(removing: true)
    }

    /// The archive field is additive: an archive written before it existed
    /// decodes with no state, and a state left over from another runtime is
    /// dropped on restore instead of rendering that runtime's status.
    @Test func theArchiveKeepsTheRuntimeStateAndDropsItAfterARuntimeSwitch() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url)
        let repository = repo(TestHTTPTransport(), local: store)
        let data = V2SessionData(snapshot: try snapshot(items: [try itemObject()]))
        let archive = V2SessionArchive(data: data, model: repository.session(id: "session"))
        #expect(archive.state?.updatedSeq == 10)
        let encoded = try JSONEncoder().encode(archive)
        let decoded = try JSONDecoder().decode(V2SessionArchive.self, from: encoded)
        #expect(decoded.state == archive.state)
        let restored = try decoded.projection(maximumItems: 100).data
        #expect(restored.state == archive.state)

        var legacy = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        legacy.removeValue(forKey: "state")
        let legacyArchive = try JSONDecoder().decode(V2SessionArchive.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        #expect(legacyArchive.state == nil)

        var switched = data
        switched.session.runtimeId = "rti_other"
        let switchedArchive = V2SessionArchive(data: switched, model: repository.session(id: "session"))
        let switchedRestore = try switchedArchive.projection(maximumItems: 100).data
        #expect(switchedRestore.state == nil)

        // A turn in flight at kill time is not a fact a relaunch can keep:
        // restoring "running" would paint a working row and gate the composer
        // until the live read. The archive keeps only settled states.
        var inFlight = data
        inFlight.state = data.state.map {
            V2RuntimeState(sessionId: $0.sessionId, runtime: $0.runtime,
                           runtimeId: $0.runtimeId, runtimeType: $0.runtimeType,
                           externalSessionId: $0.externalSessionId, status: .running,
                           selections: $0.selections, statusReason: nil, error: nil,
                           metadata: $0.metadata, updatedSeq: $0.updatedSeq + 1,
                           createdAt: $0.createdAt, updatedAt: $0.updatedAt)
        }
        let inFlightArchive = V2SessionArchive(data: inFlight, model: repository.session(id: "session"))
        #expect(inFlightArchive.state == nil)
        // It is kept apart as the pose the reader left: a relaunch soon after
        // restores it as stale facts until the live read settles it, and an
        // old one is dropped.
        #expect(inFlightArchive.liveState?.status == .running)
        let liveRestore = try inFlightArchive.projection(maximumItems: 100).data
        #expect(liveRestore.state?.status == .running)
        #expect(liveRestore.liveStateIsFresh == false)
        let lateRestore = try inFlightArchive.projection(
            maximumItems: 100,
            now: { Date().addingTimeInterval(V2SessionArchive.liveStateRestoreWindow + 60) }).data
        #expect(lateRestore.state == nil)
        repository.reset(); await store.close(removing: true)
    }
}
