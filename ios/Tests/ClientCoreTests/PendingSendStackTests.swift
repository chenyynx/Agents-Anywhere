import Foundation
import Testing
@testable import ClientCore

/// The pending-send stack (notice redesign batch 3): offline sends join the
/// send queue and clear the composer, a waiting message can be recalled back
/// into the composer, order is kept, and a recall never races a drain.
///
/// Helpers mirror `SendQueueTests`. A local write (`localWorkDidChange`) emits
/// an observation from this suite's empty repository entry, which resets the
/// injected live facts and network; every test re-asserts the state it needs
/// right before the step that reads it.
@Suite @MainActor struct PendingSendStackTests {
    private func makeSession(_ http: TestHTTPTransport) -> (V2SessionRepository, V2SessionModel) {
        let repo = repository(transport: http, realtime: TestRealtimeAPI())
        return (repo, repo.session(id: "session"))
    }

    private func makeChat(_ model: V2SessionModel, _ repo: V2SessionRepository, _ http: TestHTTPTransport) -> SessionChatModel {
        SessionChatModel(session: model, repository: repo, attachments: .init(attachmentAPI: V2AttachmentAPI(transport: http)))
    }

    private func applyLive(_ model: V2SessionModel, status: V2RuntimeStatus, sendAvailable: Bool = true,
                           sendSupported: Bool = true, sendAllowed: Bool = true, fresh: Bool = true) throws {
        var raw = try fixtureObject("snapshot")
        var state = raw["state"] as! [String: Any]
        state["status"] = status.rawValue
        raw["state"] = state
        raw["effectiveCapabilities"] = [
            "capabilities": [[
                "allowed": sendAllowed, "available": sendAvailable,
                "capabilityId": "session.send_message", "parameters": [:],
                "runtime": "claude", "runtimeId": "rti_work", "scope": "runtime",
                "sessionId": NSNull(), "supported": sendSupported,
                "unavailableReason": NSNull(), "version": "1"]],
            "revision": 10,
        ]
        var data = V2SessionData(snapshot: try decode(raw))
        data.liveStateIsFresh = fresh
        data.notices = []
        model.runtime.update(data, connection: .connected)
    }

    /// The phone loses its network: the session link reports offline and the
    /// live facts go stale, exactly as the repository publishes it.
    private func goOffline(_ model: V2SessionModel) {
        model.update(V2SessionObservation(sessionId: "session", data: nil, connection: .offline, error: nil),
                     network: V2NetworkStatus(availability: .offline))
    }

    private func goOnline(_ model: V2SessionModel) {
        model.update(V2SessionObservation(sessionId: "session", data: nil, connection: .connected, error: nil),
                     network: V2NetworkStatus(availability: .online))
    }

    private func enqueue(_ model: V2SessionModel, _ text: String) throws -> V2QueuedMessage {
        model.draft = text
        return try #require(model.enqueueDraft())
    }

    private func echo(clientID: String) throws -> V2TimelineItem {
        try decode(itemObject(clientID: clientID), as: V2TimelineItem.self)
    }

    // MARK: - Offline send

    @Test func anOfflineSendJoinsTheQueueAndClearsTheComposer() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        try applyLive(model, status: .idle)
        goOffline(model)
        #expect(!model.canSend)
        #expect(model.isSendPathOffline)
        #expect(model.permitsOfflineQueuedSend)
        #expect(chat.acceptsOfflineSend)

        model.draft = "sent while offline"
        await chat.send("sent while offline", allowsCommands: false)

        #expect(model.draft.isEmpty)
        #expect(model.sendQueue.items.map(\.content) == ["sent while offline"])
        #expect(chat.pendingStackItems.map(\.content) == ["sent while offline"])
        #expect(chat.queueEnqueueTick == 1)
        #expect(model.pendingMessages.isEmpty)
        #expect(http.count("messages") == 0)
    }

    @Test func anOfflineSendIsRefusedWhenTheRuntimeSaidItCannotSend() throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        defer { repo.reset() }
        // Offline with the runtime's last word on the capability kept: a
        // send it does not support must not be queued.
        goOffline(model)
        try applyLive(model, status: .idle, sendSupported: false, fresh: false)
        #expect(model.isSendPathOffline)
        #expect(!model.permitsOfflineQueuedSend)
    }

    @Test func theKillSwitchRestoresTheOldOfflineGate() throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        _ = try enqueue(model, "waiting")
        goOffline(model)
        // Synchronous from here to the reset: no other test can observe the
        // override across a suspension point.
        PendingSendStack.override = false
        defer { PendingSendStack.override = nil }
        #expect(!model.permitsOfflineQueuedSend)
        #expect(!chat.acceptsOfflineSend)
        #expect(chat.pendingStackItems.isEmpty)
        // The queue itself is untouched; the timeline tail draws it again.
        #expect(model.sendQueue.count == 1)
    }

    // MARK: - Recall

    @Test func recallPutsTheTextBackAndKeepsTheRestInOrder() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        goOffline(model)
        let a = try enqueue(model, "a")
        goOffline(model)
        let b = try enqueue(model, "b")
        goOffline(model)
        let c = try enqueue(model, "c")
        goOffline(model)
        #expect(chat.pendingStackItems.map(\.id) == [a.id, b.id, c.id])

        #expect(model.recallQueuedMessage(id: b.id) == .recalled)
        #expect(model.draft == "b")
        #expect(model.sendQueue.items.map(\.id) == [a.id, c.id])

        // A second recall appends on a fresh line, never overwriting the draft.
        goOffline(model)
        #expect(chat.recallQueuedMessage(id: c.id))
        #expect(model.draft == "b\nc")
        #expect(model.sendQueue.items.map(\.id) == [a.id])

        // Reconnect: what is left drains first-in, first-out.
        model.draft = ""
        goOffline(model)
        let d = try enqueue(model, "d")
        goOnline(model)
        try applyLive(model, status: .idle)
        #expect(await model.drainSendQueueIfPossible())
        #expect(a.state == .awaitingEcho)
        #expect(d.state == .queued)
        #expect(chat.pendingStackItems.map(\.id) == [d.id])
        model.confirmEcho(try echo(clientID: a.id))
        try applyLive(model, status: .idle)
        #expect(await model.drainSendQueueIfPossible())
        #expect(d.state == .awaitingEcho)
        #expect(http.count("messages") == 2)
    }

    @Test func recallBeforeAScheduledDrainRunsWinsAndNothingIsSent() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        let item = try enqueue(model, "race me")
        // Every gate opens and a drain is scheduled — but it has not run yet:
        // there is no suspension point between here and the recall.
        try applyLive(model, status: .idle)
        model.evaluateSendQueue()
        #expect(model.recallQueuedMessage(id: item.id) == .recalled)
        #expect(model.sendQueue.isEmpty)
        #expect(model.draft == "race me")

        // Let any scheduled drain run: it finds an empty queue.
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(http.count("messages") == 0)
        #expect(model.pendingMessages.isEmpty)
    }

    @Test func recallIsRefusedWhileADrainHoldsTheMessage() throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        let item = try enqueue(model, "taken")
        // The drain's first synchronous step: the head is `.sending` before
        // its flush/send suspend. A recall now must report, not act.
        item.update(.sending)
        #expect(model.recallQueuedMessage(id: item.id) == .inFlight)
        #expect(model.sendQueue.items.map(\.id) == [item.id])
        #expect(model.draft.isEmpty)

        let ticks = chat.recallRefusalTick
        #expect(chat.recallQueuedMessage(id: item.id) == false)
        #expect(chat.recallRefusalTick == ticks + 1)
        #expect(chat.error != nil)
    }

    @Test func recallAfterTheSendWasAcceptedReportsAlreadySent() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        let item = try enqueue(model, "gone")
        try applyLive(model, status: .idle)
        #expect(await model.drainSendQueueIfPossible())
        #expect(item.state == .awaitingEcho)
        #expect(model.recallQueuedMessage(id: item.id) == .alreadySent)
        #expect(model.sendQueue.items.map(\.id) == [item.id])
        #expect(model.draft.isEmpty)

        // Reconciled by its echo: nothing is waiting under that id any more.
        model.confirmEcho(try echo(clientID: item.id))
        #expect(model.recallQueuedMessage(id: item.id) == .notFound)
        #expect(http.count("messages") == 1)
    }

    @Test func aFailedDrainHandsTheMessageBackToTheStackAndItCanBeRecalled() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        let item = try enqueue(model, "boom")
        try applyLive(model, status: .idle)
        http.respond = { call in
            if call.path.hasSuffix("messages") { throw URLError(.timedOut) }
            return try http.defaultResponse(call)
        }
        #expect(await model.drainSendQueueIfPossible() == false)
        #expect(item.state == .queued)
        #expect(chat.pendingStackItems.map(\.id) == [item.id])
        #expect(model.recallQueuedMessage(id: item.id) == .recalled)
        #expect(model.draft == "boom")
        #expect(model.sendQueue.isEmpty)
    }

    // MARK: - Stack contents

    @Test func theDrainedHeadLeavesTheStackForItsPendingBubble() async throws {
        let http = TestHTTPTransport()
        let (repo, model) = makeSession(http)
        let chat = makeChat(model, repo, http)
        defer { repo.reset() }
        try applyLive(model, status: .running, sendAvailable: false)
        let first = try enqueue(model, "first")
        let second = try enqueue(model, "second")
        try applyLive(model, status: .idle)
        #expect(await model.drainSendQueueIfPossible())
        #expect(model.pendingMessages.map(\.id) == [first.id])
        #expect(chat.pendingStackItems.map(\.id) == [second.id])
    }

    // MARK: - Capsule copy

    @Test func capsuleCopyFollowsCountAndReason() {
        #expect(PendingSendCapsule.resolve(count: 0, pause: nil, isOffline: true,
                                           agentName: "Claude") == nil)

        let one = PendingSendCapsule.resolve(count: 1, pause: nil, isOffline: true,
                                             agentName: "Claude")
        #expect(one?.text == "您已离线。重新连接后将发送您的消息。")
        #expect(one?.opensSheet == false)
        #expect(one?.offersRetry == false)

        let several = PendingSendCapsule.resolve(count: 3, pause: .offline, isOffline: true,
                                                 agentName: "Claude")
        #expect(several?.text == "3 条等待中 · 您已离线。重新连接后将发送您的消息。")
        #expect(several?.opensSheet == true)

        // A single message waiting for the running turn keeps the official
        // status line («正在等待 Claude»), not no line at all.
        let waiting = PendingSendCapsule.resolve(count: 1, pause: nil, isOffline: false,
                                                 agentName: "Claude")
        #expect(waiting?.text == "正在等待 Claude")
        #expect(waiting?.opensSheet == false)
        #expect(waiting?.offersRetry == false)
        #expect(PendingSendCapsule.resolve(count: 2, pause: nil, isOffline: false,
                                           agentName: "Claude")?.text
            == "2 条等待中 · 正在等待 Claude")

        // AA is multi-agent: the waiting line names the session's agent, not
        // a hardcoded Claude.
        #expect(PendingSendCapsule.resolve(count: 1, pause: nil, isOffline: false,
                                           agentName: "Codex")?.text == "正在等待 Codex")

        // An explicit failure wins over offline and carries the retry.
        let failed = PendingSendCapsule.resolve(count: 2, pause: .failure("x"), isOffline: true,
                                                agentName: "Claude")
        #expect(failed?.tone == .failure)
        #expect(failed?.offersRetry == true)
        #expect(failed?.text == "2 条等待中 · 未送达")

        // A sticky offline pause with the path back up is not a dead end:
        // it offers the retry instead of claiming the phone is offline.
        let stuck = PendingSendCapsule.resolve(count: 1, pause: .offline, isOffline: false,
                                               agentName: "Claude")
        #expect(stuck?.tone == .failure)
        #expect(stuck?.offersRetry == true)
    }
}
