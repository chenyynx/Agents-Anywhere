import Foundation
import Observation

#if AA_TIMELINE_PROBE
/// Probe-only view of the timeline window's coherence. Production UI never
/// reads it; a frozen window shows up here as `hasNewerItems` staying true
/// while the reader is already at the newest edge.
nonisolated struct V2TimelineWindowSnapshot: Equatable, Sendable {
    var endOrderSeq = 0
    var cursorSequence = 0
    var hasNewerItems = false
    var anchoredToHistory = false
    /// Latest-page reads that were started, applied, skipped or lost. The
    /// counters exist to tell "never started" apart from "started but the
    /// result never landed" on the next device report.
    var latestStarted = 0
    var latestApplied = 0
    var latestSkipped = 0
    var latestCanceled = 0
    var latestFailed = 0
    /// Live rows refused by the newer-window guard (each one scheduled a fill).
    var deferredNewer = 0
    var lastLatest = "-"
}
#endif

/// Stable row identity: streamed changes only invalidate the affected row's observable value.
@MainActor @Observable
final class V2TimelineItemModel: Identifiable {
    let id: V2TimelineItemID
    private(set) var value: V2TimelineItem

    init(_ value: V2TimelineItem) { id = value.id; self.value = value }
    func update(_ value: V2TimelineItem) { if self.value != value { self.value = value } }
}

@MainActor @Observable
final class V2SessionRuntimeModel {
    private(set) var state: V2RuntimeState?
    private(set) var capabilities: V2RuntimeCapabilitySnapshot?
    private(set) var notices: [V2RuntimeNotice] = []
    /// Functional gate: authoritative live facts are current. Freshness is
    /// proven by a live-state read — over the subscribed socket, or by the
    /// foreground REST catch-up, which reads the same facts — so the gate does
    /// not wait for the socket handshake and opens as soon as authoritative
    /// facts are applied. Every staleness mark (stop, connection failure,
    /// offline, takeover/respond writes) closes it exactly as before, and
    /// lifecycle states that cannot carry current facts are excluded, so the
    /// gate is only ever true while a live recovery owns the data.
    private(set) var isFresh = false
    /// When the live facts last stopped being fresh (socket dropped on
    /// background, a reconnect). Nil while fresh or before the first fresh
    /// read. Lets the transcript keep the state the reader left on screen
    /// until the reconnect's authoritative facts replace it.
    private(set) var lostFreshnessAt: Date?
    /// The facts were fresh a short while ago: the last known status is what
    /// the reader saw when they left, and the reconnect will confirm or end
    /// it. Thirty minutes bounds a turn that ended long before the return.
    var wasFreshRecently: Bool {
        if isFresh { return true }
        guard let lostFreshnessAt else { return false }
        return Date().timeIntervalSince(lostFreshnessAt) < 30 * 60
    }
    /// Optimistic turn end after an accepted interrupt. The ack proves the
    /// runtime stopped the turn, but the frames that say so can be late or
    /// lost, so the composer gates read the post-stop turn-window shape until
    /// authoritative facts (or an explicit rollback) end the prediction. It
    /// never writes the projected state, never counts as an authoritative
    /// turn ending, and is only honoured while the projection is fresh.
    private(set) var predictedIdle = false
    /// The user's stop tap is on the wire but has not been acknowledged yet.
    ///
    /// Deliberately not `predictedIdle`: that one opens the composer's send
    /// window and may only speak after the ack. This one settles the
    /// transcript's working pose at the tap, because the round trip
    /// (server → connector → SDK stop) can take seconds and the step row
    /// otherwise keeps spinning after the user stopped it (device
    /// 2026-11-14). A refused stop clears it and the pose comes back.
    private(set) var stopRequested = false
    /// Authoritative turn endings: transitions of the projected state from a
    /// turn in flight to `idle`, applied while live facts were fresh. The
    /// completion cue keys off this instead of a raw status edge so that a
    /// status no authoritative source ever confirmed (an optimistic
    /// prediction, a selection write response) cannot announce a completion.
    private(set) var authoritativeTurnEnds = 0
    /// An accepted stop is still waiting for its authoritative idle. Consumed
    /// by the idle transition so the "reply finished" cue can tell a stopped
    /// turn from a completed one (the user's stop already played its tap
    /// feedback; a completion buzz behind it reads as a stray second one).
    private(set) var pendingStopEnd = false
    /// Whether the newest authoritative turn ending came from a user stop.
    private(set) var lastTurnEndWasStop = false
    /// A turn ending observed while live facts were stale, waiting for a fresh
    /// confirmation. Carries whether the user's stop caused it.
    ///
    /// A recovery snapshot can deliver `running → idle` before live facts
    /// re-confirm freshness, and dropping that edge leaves the footer gate
    /// open for the rest of the session — the next userless wake turn then
    /// takes the finished turn's footer away (pp 2026-11-22,
    /// `sess_MnWJXS5vTqBc6Q`: fresh=0 idle at 00:07:02, background wake at
    /// 00:18:29, footer hosts 17→16 and only back at 00:21:18). The count
    /// stays freshness-gated; the ending is only deferred until fresh facts
    /// still report idle. A fresh in-flight status voids it.
    private var deferredTurnEnd: Bool?

    func allows(_ id: V2CapabilityID) -> Bool {
        guard isFresh, let capability = capabilities?.capability(id: id) else { return false }
        guard capability.allowed else { return false }
        if predictedIdle, capability.supported {
            // The accepted stop already closed the turn window: report the
            // post-stop shape of the two complementary turn capabilities
            // (docs/api/capabilities.md) and leave every other capability —
            // and every unavailable runtime — exactly as the snapshot says.
            switch id {
            case "session.send_message": return true
            case "session.interrupt": return false
            default: break
            }
        }
        return capability.supported && capability.available
    }

    /// Whether a file can travel with a message, from fresh facts only.
    /// `unknown` keeps the composer honest while no authoritative snapshot
    /// exists (launch, reconnect, offline): a long paste still becomes a local
    /// file card, and the send gate speaks once the facts arrive. This is
    /// deliberately not `allows("runtime.attachment")`: availability is a
    /// delivery question, not a "should the editor measure 4 MB" question.
    var attachmentDelivery: AttachmentDelivery {
        guard isFresh, let capabilities else { return .unknown }
        guard let capability = capabilities.capability(id: "runtime.attachment") else { return .unavailable }
        return capability.supported && capability.allowed ? .deliverable : .unavailable
    }

    /// Whether the predicted idle is currently in force for composer gating.
    /// A prediction only gets to speak while the projection is fresh; once
    /// fresh facts stop flowing, the last authoritative state is the honest
    /// one (and the stop affordance stays reachable through its own gate).
    var isPredictedIdle: Bool { predictedIdle && isFresh }

    /// The stop affordance's gate. Interrupt is idempotent on the server —
    /// an already-finished turn answers 409 and is treated as success — so a
    /// stale projection must not turn a user's stop tap into a silent no-op:
    /// with a last-known supported, allowed capability the button stays live
    /// and every outcome lands on the existing error channel.
    func permitsInterruptAttempt() -> Bool {
        guard let capability = capabilities?.capability(id: "session.interrupt") else { return false }
        guard capability.supported, capability.allowed else { return false }
        return capability.available || !isFresh
    }

    func beginStopRequest() {
        guard !stopRequested else { return }
        stopRequested = true
    }

    func endStopRequest() {
        guard stopRequested else { return }
        stopRequested = false
    }

    func beginPredictedIdle() {
        guard !predictedIdle else { return }
        predictedIdle = true
        pendingStopEnd = true
    }

    /// Ends the prediction. Called when authoritative facts land (truth wins)
    /// and when the follow-up read fails (the optimistic value rolls back).
    func endPredictedIdle() {
        guard predictedIdle else { return }
        predictedIdle = false
    }

    /// Counts one authoritative turn ending. The only writer of
    /// `authoritativeTurnEnds`, so the footer gate and the completion cue
    /// cannot disagree about what a confirmed ending is.
    private func finishTurnEnd(wasStop: Bool) {
        lastTurnEndWasStop = wasStop
        pendingStopEnd = false
        deferredTurnEnd = nil
        authoritativeTurnEnds += 1
    }

    func update(_ data: V2SessionData?, connection: V2SessionConnectionState) {
        let previousStatus = state?.status
        let previousFresh = isFresh
        let previousEnds = authoritativeTurnEnds
        let previousRuntimeID = state?.runtimeId
        if state != data?.state { state = data?.state }
        if capabilities != data?.capabilities { capabilities = data?.capabilities }
        let notices = data?.notices ?? []
        if self.notices != notices { self.notices = notices }
        let carriesCurrentFacts: Bool
        switch connection {
        case .connected, .connecting, .reconnecting: carriesCurrentFacts = true
        case .inactive, .offline, .failed: carriesCurrentFacts = false
        }
        let fresh = data?.liveStateIsFresh == true && carriesCurrentFacts
        if isFresh != fresh {
            isFresh = fresh
            lostFreshnessAt = fresh ? nil : Date()
        } else if !fresh, lostFreshnessAt == nil, let sessionID = data?.session.id,
                  let lastFresh = RuntimeFreshnessMemo.lastFresh(sessionID) {
            // Cold launch: this process has no in-memory freshness history, so
            // the cached state (a turn the reader watched running) would draw
            // without its working row until the live read lands ~2 s later.
            // Seed the loss time from the persisted marker; a launch after the
            // window gets nothing, and the live read settles it either way.
            lostFreshnessAt = lastFresh
        }
        if fresh, let sessionID = data?.session.id {
            RuntimeFreshnessMemo.markFresh(sessionID)
        }
        let appliedStatus = data?.state?.status
        if appliedStatus?.isTurnInFlight == true {
            // A turn is in flight: an ending observed while facts were stale
            // cannot be confirmed by it, and this episode has its own ending.
            deferredTurnEnd = nil
            if previousStatus?.isTurnInFlight != true {
                // A new turn started before the stopped one ever reported idle:
                // the stop's ending will never arrive, so do not let the flag
                // mute a later completion.
                pendingStopEnd = false
            }
        } else if appliedStatus == .idle {
            if previousStatus?.isTurnInFlight == true {
                if fresh {
                    finishTurnEnd(wasStop: pendingStopEnd)
                } else if deferredTurnEnd == nil {
                    // Seen through a stale observation (a recovery snapshot,
                    // a projection marked stale on an event gap). Keep it
                    // instead of dropping it; the next fresh apply that still
                    // reports idle is the same ending, confirmed.
                    deferredTurnEnd = pendingStopEnd
                }
            } else if let wasStop = deferredTurnEnd, fresh {
                finishTurnEnd(wasStop: wasStop)
            }
        }
        // Probe (b1287): the turn-end UI (footer gate, completion cue) keys on
        // this transition, but the device log could not say whether the state
        // event, the freshness gate or the observed model update is what
        // delays it (~1.3 s between the server's idle event and the footer on
        // 2026-11-17). One line per status change / freshness flip / end
        // count — never per streaming flush.
        let appliedRuntimeID = data?.state?.runtimeId
        if previousStatus != appliedStatus || previousFresh != isFresh
            || previousEnds != authoritativeTurnEnds
            || previousRuntimeID != appliedRuntimeID {
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.state",
                sessionID: data?.session.id,
                detail: [
                    "from": previousStatus.map { String(describing: $0) } ?? "-",
                    "to": appliedStatus.map { String(describing: $0) } ?? "-",
                    "seq": String(data?.state?.updatedSeq ?? 0),
                    "fresh": isFresh ? "1" : "0",
                    "turnEnds": String(authoritativeTurnEnds),
                    // 1 while an ending seen through a stale observation is
                    // waiting for fresh facts to confirm it. Without it a log
                    // cannot tell "never saw the ending" from "saw it stale"
                    // (pp 2026-11-22).
                    "defer": deferredTurnEnd == nil ? "0" : "1",
                    "hasState": data?.state == nil ? "0" : "1",
                    "connection": String(describing: connection),
                    // A new runtime instance id means the connector restarted
                    // (every connector restart mints one). Without it a client
                    // log could not tell a restart apart from a plain
                    // reconnect (pp 2026-11-19).
                    "runtime": data?.state?.runtime ?? "-",
                    "runtimeId": appliedRuntimeID ?? "-",
                ],
                dedupe: false)
        }
    }
}

@MainActor @Observable
final class V2PendingMessage: Identifiable {
    enum Delivery: Hashable {
        case sending, accepted, confirmed
        case uncertain(V2ClientFailure)
        case rejected(V2ClientFailure)
    }
    let id: String
    let content: String
    private(set) var attachmentIDs: [V2AttachmentID]
    let localAttachmentIDs: [String]
    private(set) var attachments: [ChatAttachment]
    private(set) var delivery: Delivery = .sending
    /// A steering message: the row is still optimistic. Its real timeline row
    /// is published by the connector only when the runtime reads it, so while
    /// this record is alive the UI shows 「正在等待 Claude」, or
    /// 「已提交，下一轮送达」 once the turn is over without an echo — never a
    /// failure verdict: only the interrupt response's `steerOutcomes` can
    /// declare it withdrawn.
    var isSteer = false
    var didRestoreDraft = false
    /// Unresolved records this bubble replaces: the draft was restored from
    /// them and the user sent again (possibly after editing). They leave the
    /// timeline together with this record's confirming echo, so a successful
    /// retry cannot strand the old bubble at the tail forever.
    var supersededPendingIDs: [String] = []

    /// While true the write's outcome is unknown and no echo has arrived, so
    /// sending the identical draft again would risk a duplicate.
    var blocksRepeatSend: Bool {
        switch delivery {
        case .sending, .accepted, .uncertain: return true
        case .rejected, .confirmed: return false
        }
    }

    /// `rejected` records never reached the server and are safe to retire once
    /// the user resolves them by sending again; `uncertain` ones are the ghost
    /// this supersede chain exists for.
    var isSupersedable: Bool {
        switch delivery {
        case .uncertain, .rejected: return true
        case .sending, .accepted, .confirmed: return false
        }
    }

    init(id: String, content: String, attachmentIDs: [V2AttachmentID], localAttachmentIDs: [String] = [], attachments: [ChatAttachment] = []) {
        self.id = id; self.content = content; self.attachmentIDs = attachmentIDs
        self.localAttachmentIDs = localAttachmentIDs
        self.attachments = attachments
    }

    func bindUpload(_ file: V2AttachmentReference, localID: String) {
        guard let index = attachments.firstIndex(where: { $0.id == localID }) else { return }
        attachments[index].uploaded = file
        attachmentIDs = attachments.compactMap { $0.uploaded?.fileId }
    }

    func update(_ delivery: Delivery) {
        // An authoritative echo can arrive before the HTTP request completes
        // or fails. `.rejected` is sticky too: a withdrawal can land while the
        // steer's own HTTP response is still in flight, and the late
        // `.accepted` must not resurrect a record the runtime already dropped.
        if case .confirmed = self.delivery { return }
        if case .rejected = self.delivery { return }
        self.delivery = delivery
    }
}

/// SwiftUI owns a reference obtained from repository.session(id:). Use connect() in
/// a view .task; cancellation releases that view's subscription. DTOs never own I/O.
@MainActor @Observable
final class V2SessionModel: Identifiable {
    /// The client-side key. A creation handoff renames this in place
    /// (`V2SessionRepository.bindCreation`): the staged local entry becomes the
    /// server session instead of being replaced, so the page that already
    /// mounted keeps this model object. Late holders of the retired id resolve
    /// through the repository's rename map.
    private(set) var id: V2SessionID
    /// The identity views key on. It never changes, including through the
    /// creation rename: `.id(session.id)` remounted the chat page when the
    /// local creation was bound, and the re-mounted page played the send's
    /// entrance a second time (pp 2026-11-15).
    let presentationKey: V2SessionID
    let scope: V2ClientScope
    let runtime = V2SessionRuntimeModel()
    let notices = SessionNoticeStore()
    private(set) var metadata: V2SessionMeta?
    private(set) var timeline: [V2TimelineItemModel] = []
    private(set) var connection = V2SessionConnectionState.inactive
    private(set) var network = V2NetworkStatus()
    private(set) var failure: V2ClientFailure?
    /// The last self-heal disclosure the repository published: the session's
    /// data was rebuilt from a snapshot because the incremental recovery could
    /// not be applied. One-shot: the session page clears it via
    /// `clearRecoveryNotice()` once shown, so re-entering the page cannot replay
    /// it, while a later rebuild (a higher `snapshotRecoveryCount`) publishes a
    /// fresh value that opens again.
    private(set) var recoveryNotice: V2SessionRecoveryNotice?
    /// The notification-type notices this session has already acknowledged (see
    /// `V2NotificationAcknowledgements`). Carried on the observation beside the
    /// recovery disclosure so the one-shot filter reads durable state rather
    /// than the view-scoped toast store.
    private(set) var acknowledgedNotifications = V2NotificationAcknowledgements()
    private(set) var hasOlderItems = false
    /// Whether the local row store still holds rows older than the window.
    /// `hasOlderItems` is the server's flag; the pager loads when either is true.
    private(set) var localOlderAvailable = false
    var canLoadOlder: Bool { hasOlderItems || localOlderAvailable }
    private(set) var hasNewerItems = false
#if AA_TIMELINE_PROBE
    /// Written by the repository on every emit; read only by the timeline
    /// probe. Kept off the observation graph so it cannot invalidate a view.
    @ObservationIgnored private(set) var windowSnapshot = V2TimelineWindowSnapshot()
    func updateWindowSnapshot(_ value: V2TimelineWindowSnapshot) {
        if windowSnapshot != value { windowSnapshot = value }
    }
#endif
    /// Whether the window was read from a server that excluded SubAgent child
    /// rows (`excludeAgentChildren`). The SubAgent panel reads it: a card's own
    /// row being present says nothing about activity rows in such a window.
    private(set) var windowExcludesAgentChildren = false
    /// The projection's active SubAgent cards, mirroring the same field on
    /// `V2SessionData`. They are read beside the presented rows so the capsule
    /// does not depend on which part of the timeline the client holds.
    private(set) var activeAgentCards: [V2ActiveAgentCard] = []
    /// The newest pulse from the live receive path (a fresh id rings once);
    /// nil before the first arrival. The orb view drops it on its own when the
    /// pulse setting is off or Reduce Motion is on — the model never judges
    /// presentation.
    private(set) var incomingPulse: OrbPulse?
    private(set) var isLoading = false
    /// One open-time pass of the TakeBack reconciliation: a `.sending` /
    /// `.accepted` record restored from the local archive has no request behind
    /// it any more (device 2026-11-20 — the stop-left orphan even survived a
    /// relaunch through the archive).
    private var didReconcileRestoredPendings = false
    private(set) var isLoadingHistory = false
    private(set) var isValid = true
    var isPerformingAction = false
    private(set) var pendingMessages: [V2PendingMessage] = []
    private(set) var awaitingReplyID: String?
    /// Stops this client observed itself, anchored to the last main-agent row
    /// it held at the ack. Restored from the session archive so the notice
    /// survives a relaunch (pp 2026-11-14). Server-derived markers (the
    /// connector's `content.turnInterrupted` flag) win over these when both
    /// name the same turn — see `interruptedTurns`.
    private(set) var localInterruptedTurns: [V2InterruptedTurnMarker] = []
    /// Lazily merged view of `localInterruptedTurns` + the timeline's
    /// `turnInterrupted` flags. Every read used to copy and rescan the whole
    /// timeline; a single rebuild reads it two or three times, so cache it
    /// until the next timeline apply (or a local marker change).
    @ObservationIgnored private var cachedInterruptedTurns: [V2InterruptedTurnMarker]?
    /// Set when the composer's text came back from an unresolved send record;
    /// the next send from that draft replaces the record once it is confirmed.
    @ObservationIgnored private(set) var draftRestoredFromPendingID: String?
    /// The unresolved record that just made sendDraft/enqueueDraft a no-op.
    /// The chat layer reads it to explain the silence instead of swallowing
    /// the tap (2026-10-27: a user had to guess and delete a character before
    /// the message would leave).
    private(set) var blockedSendPendingID: String?
    /// The session's outbound queue: messages the user committed while a turn
    /// was running. Session-scoped like `pendingMessages`, so navigating away
    /// and back keeps it, and persisted with the archive so it survives a
    /// relaunch.
    let sendQueue = V2SendQueue()
    @ObservationIgnored private var queueDrainTask: Task<Void, Never>?
    /// Accepted direct sends waiting for their echo. A stalled socket can drop
    /// the echo event entirely; without a nudge the optimistic bubble spins
    /// forever even though the server persisted the row (device 2026-10-31
    /// 14:50: the `行` pending survived minutes and every later read).
    @ObservationIgnored private var echoWatchdogs: [String: Task<Void, Never>] = [:]
    /// Delay between display heal reads for an accepted send. Injected so a
    /// test can drive the watchdog without waiting the production 30 s.
    @ObservationIgnored private let echoWatchdogDelay: Duration
    /// How many heal reads the watchdog may issue. Each is independent; the
    /// bubble never becomes "uncertain" because the write was acknowledged.
    @ObservationIgnored private let echoHealAttempts: Int
    /// When the current head entered `.awaitingEcho`. A drained message waits
    /// this long for its authoritative echo before the queue stops trusting the
    /// HTTP accept alone; see `awaitingEchoTimeout`.
    @ObservationIgnored private(set) var awaitingEchoSince: Date?
    let composer = ComposerDraft()
    let attachmentPreviews = ChatAttachmentStore()
    /// C3: the SubAgent panel's on-demand child rows and their offline cache.
    /// Session-scoped so it outlives the sheet, feeds the local archive, and
    /// keeps a cold offline launch from opening the panel on an empty body.
    let subAgentActivity: SubAgentActivityStore
    var draft: String {
        get { composer.text }
        set { composer.text = newValue }
    }
    var draftAttachmentIDs: [V2AttachmentID] = []
    @ObservationIgnored private weak var repository: V2SessionRepository?
    @ObservationIgnored private var rowsByID: [V2TimelineItemID: V2TimelineItemModel] = [:]

    init(id: V2SessionID, scope: V2ClientScope, repository: V2SessionRepository,
         echoWatchdogDelay: Duration = .seconds(30),
         echoHealAttempts: Int = 3) {
        self.id = id; self.presentationKey = id
        self.scope = scope; self.repository = repository
        self.echoWatchdogDelay = echoWatchdogDelay
        self.echoHealAttempts = max(1, echoHealAttempts)
        // The repository holds this model through its entries; the closures
        // capture it weakly so the store cannot close that cycle. A completed
        // read marks the session dirty so the local archive picks the rows up.
        subAgentActivity = SubAgentActivityStore(
            fetch: { [weak repository] parentItemId, beforeOrderSeq in
                guard let repository else { throw CancellationError() }
                return try await repository.loadSubAgentChildren(
                    sessionId: id, parentItemId: parentItemId, beforeOrderSeq: beforeOrderSeq, limit: 100)
            },
            onCacheChanged: { [weak repository] in
                repository?.activityCacheDidChange(sessionID: id)
            }
        )
        // An emptied editor means the user moved on: the restored draft is no
        // longer a retry of the unresolved record. This mirrors the archive,
        // which never persists provenance for an empty draft.
        composer.onTextBecameEmpty = { [weak self] in
            self?.draftRestoredFromPendingID = nil
        }
    }

    /// Renames the client-side key for a creation handoff. Only the repository's
    /// `bindCreation` calls this, together with re-keying its entry map; the
    /// model object (and therefore the page's view state) survives, and
    /// `presentationKey` keeps the identity stable.
    func rebind(to newID: V2SessionID) {
        guard id != newID else { return }
        id = newID
    }

    var canSend: Bool { isValid && runtime.allows("session.send_message") && !notices.notices.contains { $0.blocks(id) } }
    var hasLocalWork: Bool { !draft.isEmpty || !composer.attachments.isEmpty || !draftAttachmentIDs.isEmpty || !pendingMessages.isEmpty || notices.hasDraft || !sendQueue.items.isEmpty }

    // MARK: Send queue

    /// Whether the session may commit a draft to the queue at all. Unlike
    /// `canSend` this reads the capability's *support* and *permission*, not
    /// its availability: enqueuing is legal precisely when a *send* is not —
    /// that is the whole point of the queue.
    var permitsQueuedSend: Bool {
        guard runtime.isFresh, let send = runtime.capabilities?.capability(id: "session.send_message") else { return false }
        return send.supported && send.allowed
    }
    /// The queue is held when it was explicitly paused (a drain/retry failure)
    /// or when the network is down and there is something waiting.
    var isSendQueuePaused: Bool {
        sendQueue.explicitPause != nil || (network.availability == .offline && !sendQueue.isEmpty)
    }
    /// What the paused banner prints. An explicit failure wins over the derived
    /// offline reason, so a send that failed while the path was up still names
    /// its failure; a purely offline pause reads as a connection problem.
    var queuePauseForDisplay: V2SendQueuePause? {
        if let explicit = sendQueue.explicitPause { return explicit }
        if network.availability == .offline && !sendQueue.isEmpty { return .offline }
        return nil
    }

    /// Reads the composer (text + attachments) into a queued message, clears
    /// the composer, and flags the local work. Returns nil when there is
    /// nothing to queue. Attachments travel with the message; the eager upload
    /// is the caller's to start.
    @discardableResult func enqueueDraft() -> V2QueuedMessage? {
        blockedSendPendingID = nil
        guard isValid else { return nil }
        let content = draft
        let attachments = composer.attachments
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return nil }
        // The queue is the other way a draft leaves the composer; it must
        // refuse the same unresolved duplicate the send path refuses.
        if let blocking = unresolvedPending(matching: content, localAttachmentIDs: composer.attachments.map(\.id)) {
            blockedSendPendingID = blocking.id
            return nil
        }
        let item = V2QueuedMessage(content: content, attachments: attachments)
        // Before `composer.clear()` below: the clear drops the provenance.
        item.supersededPendingIDs = takeSupersededPendingIDs()
        attachmentPreviews.remember(attachments, clientID: item.id)
        sendQueue.enqueue(item)
        composer.clear(); draftAttachmentIDs = []
        repository?.localWorkDidChange(sessionID: id)
        // A message committed as the turn ends must not wait for the next frame:
        // if every gate already stands open, the queue drains from here.
        evaluateSendQueue()
        return item
    }

    /// Drops a waiting message. A message already on the wire is past the point
    /// of a safe local withdrawal, so it is left alone (the UI greys the item).
    func withdrawQueuedMessage(id: String) {
        guard let item = sendQueue.items.first(where: { $0.id == id }), item.state == .queued else { return }
        sendQueue.remove(id: id)
        // `id` is the queue item's here; the repository wants the session's.
        repository?.localWorkDidChange(sessionID: self.id)
        evaluateSendQueue()
    }

    /// Moves a waiting message back into the composer so it can be rewritten:
    /// the message leaves the queue and its text is appended to any draft
    /// already present (a fresh line), never overwriting it. Attachments merge
    /// in too. As with withdraw, only a still-`queued` item may be edited.
    func editQueuedMessage(id: String) {
        guard let item = sendQueue.items.first(where: { $0.id == id }), item.state == .queued else { return }
        sendQueue.remove(id: id)
        // The retry chain travels back with the text, so the next send from
        // this edited draft still retires the records the queued retry replaced.
        if let origin = item.supersededPendingIDs.first { draftRestoredFromPendingID = origin }
        if composer.text.isEmpty {
            draft = item.content
        } else {
            draft = composer.text + "\n" + item.content
        }
        composer.attachments.append(contentsOf: item.attachments)
        draftAttachmentIDs = composer.attachments.compactMap { $0.uploaded?.fileId }
        // `id` is the queue item's here; the repository wants the session's.
        repository?.draftDidChange(sessionID: self.id)
        repository?.localWorkDidChange(sessionID: self.id)
        evaluateSendQueue()
    }

    /// Recalls (撤回发送) a waiting message: it leaves the queue and its text
    /// returns to the composer (appended on a fresh line to any draft already
    /// there), attachments included.
    ///
    /// Race safety: the queue, the drain and this method all run on the main
    /// actor, and the drain moves the head to `.sending` synchronously — no
    /// suspension point between its gates and that state change. So a recall
    /// either runs first (the drain then finds the next head, or nothing) or
    /// sees `.sending` / `.awaitingEcho` and reports instead of acting. A drain
    /// whose send fails rolls the head back to `.queued`, after which a recall
    /// is legal again. Like `editQueuedMessage` it writes the draft and
    /// local-work marks under the session's own id.
    /// Binds one eager upload to its queued message. Kept on the session so the
    /// chat layer never reaches into the message's storage directly.
    func bindQueueUpload(itemID: String, localID: String, file: V2AttachmentReference) {
        guard let item = sendQueue.items.first(where: { $0.id == itemID }) else { return }
        item.bindUpload(file, localID: localID)
        // Binding replaces the content's `local:<uuid>` fileId with the server
        // id, which changes its cacheKey. Re-key the local preview under the
        // new key, as the pending upload path does, or the queued thumbnail
        // vanishes the moment the bytes land.
        attachmentPreviews.remember(item.attachments, clientID: item.id)
    }

    func localWorkDidChange() { repository?.localWorkDidChange(sessionID: id) }

    /// Every turn whose reply was stopped, anchored to the row its notice
    /// follows. Local ack markers are merged with the durable markers the
    /// connector stamps on the stopped turn's last main row
    /// (`content.turnInterrupted`); the server-derived marker wins the anchor
    /// when both name the same turn, because it is the one every device and
    /// every relaunch sees.
    var interruptedTurns: [V2InterruptedTurnMarker] {
        if let cachedInterruptedTurns { return cachedInterruptedTurns }
        let merged = InterruptedTurnMarkers.merge(local: localInterruptedTurns,
                                                  timeline: timeline.map(\.value))
        cachedInterruptedTurns = merged
        return merged
    }

    /// A genuinely late row arrives alone or in a small batch. A bulk load
    /// (history page, rebuild, cold restore) replays hundreds of historical
    /// stopped-turn tool rows; logging each first appearance buried the
    /// tripwire it exists for (device 2026-11-21: 300 lines in one apply).
    private static let postStopLateAppearanceLimit = 8

    /// Tripwire for "a stopped turn's tool row moved after the stop".
    ///
    /// The visible flash was one symptom of this data path; a late `running`
    /// write, a status bouncing back, or a single row arriving after the card
    /// lands here. Diagnostics only (the reader keeps that file); every status
    /// change is recorded with the gates that decide the drawn pose, so a
    /// recurrence can be told from normal convergence.
    private func recordPostStopToolChange(
        _ item: V2TimelineItem,
        from previous: V2TimelineItemStatus?
    ) {
        ClientDiagnosticsLog.shared.record(
            kind: "timeline.tool.after_stop",
            sessionID: id,
            detail: [
                "item": item.id,
                "from": previous?.rawValue ?? "none",
                "to": item.status.rawValue,
                "revival": item.status == .running ? "1" : "0",
                "revision": String(item.revision),
                "updatedSeq": String(item.updatedSeq),
                "fresh": runtime.isFresh ? "1" : "0",
                "stopRequested": runtime.stopRequested ? "1" : "0",
                "predictedIdle": runtime.predictedIdle ? "1" : "0",
            ])
    }

    /// Cold-open recovery: the runtime still names the interrupt as the reason
    /// it is idle, so the newest turn can be recovered even though the live
    /// ack happened on a previous launch.
    ///
    /// The anchor is whatever row is newest *now*, so this stays a fallback:
    /// once the timeline carries a durable `turnInterrupted` marker the fact
    /// is already represented, and a second local anchor only duplicates the
    /// card — on whichever turn's row happens to be newest (device
    /// 2026-11-14: one stop drew a card on the stopped turn and a second card
    /// under the prompt sent three seconds later).
    func noteAuthoritativeInterruptIfNeeded() {
        guard let marker = InterruptedTurnMarkers.authoritativeAnchor(
            timeline: timeline.map(\.value),
            existing: interruptedTurns,
            isIdleInterrupt: !runtime.stopRequested
                && !runtime.predictedIdle
                && runtime.state?.status == .idle
                && runtime.state?.metadata["source"]?.stringValue
                    == "claude.session.interrupt"
        ) else { return }
        localInterruptedTurns.append(marker)
        cachedInterruptedTurns = nil
        repository?.draftDidChange(sessionID: id)
    }

    private func hasInterruptedMarker(for item: V2TimelineItem) -> Bool {
        interruptedTurns.contains {
            $0.anchorItemID == item.id
                || ($0.turnID != nil && $0.turnID == item.turnId)
        }
    }

    private func lastMainAgentItem() -> V2TimelineItem? {
        // Sub-agent child rows live in the same array but not in the chat
        // timeline; anchoring on one would never find a row to sit after.
        timeline.last {
            $0.value.raw["content"]?["parentItemId"] == nil
        }?.value
    }

    /// Cheap gate before spawning a drain: nothing to do, or still paused, and
    /// no task is started. Otherwise a single-flight drain runs in the
    /// background; `drainSendQueueIfPossible` is the testable core it calls.
    func evaluateSendQueue() {
        // A head whose echo never landed must not pin the queue forever, so the
        // staleness check runs before any guard that a stuck head would satisfy.
        demoteStaleAwaitingEcho(now: Date())
        guard isValid, !sendQueue.items.isEmpty, !isSendQueuePaused, queueDrainTask == nil else { return }
        // Only a waiting head is drainable; while one is on the wire the queue
        // is holding by design, so there is nothing to evaluate.
        guard sendQueue.head?.state == .queued else { return }
        queueDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.queueDrainTask = nil }
            _ = await self.drainSendQueueIfPossible()
        }
    }

    /// A drained message waits this long for its echo. HTTP accepted the write,
    /// but only the echo proves the message reached the timeline; past the
    /// window the client stops waiting and hands the record to the existing
    /// uncertain-pending path (same shape a relaunch would produce), which
    /// keeps it visible and releasable instead of pinning the queue's head.
    static let awaitingEchoTimeout: TimeInterval = 60

    /// Demotes the head out of `.awaitingEcho` once its echo window has lapsed.
    /// - Parameter now: injectable so tests can drive the window without waiting.
    func demoteStaleAwaitingEcho(now: Date) {
        guard let since = awaitingEchoSince, now.timeIntervalSince(since) >= Self.awaitingEchoTimeout,
              let head = sendQueue.head, head.state == .awaitingEcho else { return }
        // The drain already staged this record's pending bubble, so the stale
        // path upgrades that same record instead of minting a second bubble
        // with the same id. The fallback covers a queue item restored without
        // its pending (e.g. a record written by an older client).
        let pending: V2PendingMessage
        if let existing = pendingMessages.first(where: { $0.id == head.id }) {
            pending = existing
        } else {
            pending = V2PendingMessage(id: head.id, content: head.content, attachmentIDs: head.attachmentIDs,
                localAttachmentIDs: head.attachments.map(\.id), attachments: head.attachments)
            // Same construction as a restored uncertain record, so the bubble, its
            // duplicate warning and the late-echo reconciliation all behave alike.
            attachmentPreviews.remember(head.attachments, clientID: head.id)
            pendingMessages.append(pending)
        }
        let failure = V2ClientFailure(kind: .unavailable, message: String(localized: "上次发送的结果尚未确认，正在同步记录。请确认后再重试。"))
        pending.update(.uncertain(failure))
        awaitingEchoSince = nil
        if awaitingReplyID == head.id { awaitingReplyID = nil }
        sendQueue.remove(id: head.id)
        localWorkDidChange()
        evaluateSendQueue()
    }

    /// Sends the queue's head when every gate is open, then stops — the next
    /// message waits for this one's echo. Returns whether a send was issued.
    ///
    /// The queue row is the pre-send shape only. From the moment the message
    /// takes the wire it is the same optimistic `V2PendingMessage` a normal
    /// send uses (id = the queue row's id), so the echo upgrades one row in
    /// place; the queue row stops drawing once that pending row exists. The
    /// earlier "the queue row stands in for the pending bubble" split made the
    /// echo row and the bubble two objects laid out in different passes — the
    /// page dropped one bubble height when the queue released it (device
    /// 2026-11-14). A failure still never refills the composer: the content
    /// remains in the queue.
    @discardableResult func drainSendQueueIfPossible() async -> Bool {
        guard let repository, isValid, !Task.isCancelled else { return false }
        guard !sendQueue.items.isEmpty, !isSendQueuePaused else { return false }
        guard network.availability != .offline else { return false }
        guard runtime.isFresh, let status = runtime.state?.status, status == .idle || status == .error else { return false }
        guard canSend else { return false }
        guard let head = sendQueue.head, head.state == .queued, head.isUploadComplete else { return false }
        head.update(.sending)
        let pending = V2PendingMessage(
            id: head.id, content: head.content, attachmentIDs: head.attachmentIDs,
            localAttachmentIDs: head.attachments.map(\.id), attachments: head.attachments)
        pending.supersededPendingIDs = head.supersededPendingIDs
        attachmentPreviews.remember(head.attachments, clientID: head.id)
        pendingMessages.append(pending)
        awaitingReplyID = head.id
        do {
            await repository.flushCache()
            guard isValid, head.state == .sending else {
                discardStagedPending(id: head.id)
                return false
            }
            // A cancelled drain (the session went away mid-flush) must not leave
            // the head marked as on-the-wire, or the queue would hold forever.
            guard !Task.isCancelled else {
                discardStagedPending(id: head.id)
                head.update(.queued)
                return false
            }
            _ = try await repository.send(sessionId: id, content: head.content, attachmentIDs: head.attachmentIDs, clientMessageID: head.id)
            guard isValid else { return true }
            // The send is on the wire; the echo upgrades this same pending
            // row. Until then no further message is drained, and this stamp
            // arms the echo window. An echo can win the race against the HTTP
            // response: confirmEcho already removed the head, so this branch
            // must not re-arm the window on a detached row.
            pending.update(.accepted)
            if sendQueue.head === head {
                head.update(.awaitingEcho)
                awaitingEchoSince = Date()
            }
            return true
        } catch {
            guard isValid else { return false }
            // A failure leaves the message queued and pauses the whole queue:
            // the banner is the only notice, and the only way back is retry.
            discardStagedPending(id: head.id)
            head.update(.queued)
            sendQueue.pause(.failure(V2ClientFailure(error).message))
            repository.localWorkDidChange(sessionID: id)
            return false
        }
    }

    /// Drops the optimistic bubble staged by a drain that never reached its
    /// echo. A confirmed record is owned by the presentation until its echo
    /// row is published, so it is never touched here.
    private func discardStagedPending(id: String) {
        pendingMessages.removeAll { $0.id == id && $0.delivery != .confirmed }
        if awaitingReplyID == id { awaitingReplyID = nil }
    }

    func connect() async {
        guard let repository, isValid else { return }
        for await _ in repository.observe(sessionId: id) {
            if Task.isCancelled { break }
        }
    }

    func load() async {
        guard let repository, isValid, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do { _ = try await repository.load(sessionId: id); if isValid { failure = nil } }
        catch { if isValid { failure = V2ClientFailure(error) } }
        scheduleRestoredPendingReconcile()
    }

    /// Runs the stop-path reconciliation once per open: archive-restored
    /// records cannot have a live request, so the same settle + authoritative
    /// read decides whether they were ever written (pp 2026-11-20).
    private func scheduleRestoredPendingReconcile() {
        guard !didReconcileRestoredPendings else { return }
        didReconcileRestoredPendings = true
        Task { [weak self] in
            // The archive is applied as part of `load`; one beat more so the
            // gate in the reclaim sees the restored records.
            try? await Task.sleep(for: .milliseconds(300))
            await self?.reclaimUnconfirmedPendingsAfterStop()
        }
    }

    func refresh() async {
        guard let repository, isValid, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do { _ = try await repository.refresh(sessionId: id); if isValid { failure = nil } }
        catch { if isValid { failure = V2ClientFailure(error) } }
    }

    /// Loads one older page and reports whether the held window gained rows.
    ///
    /// A read that gains nothing (the conversation's start, or a failed read)
    /// has no snapshot for the timeline adapter to carry, so the bridge must
    /// close its history-paging cycle itself — otherwise `historyPaging` stays
    /// set until the controller's 15 s bound and every status-bar tap in that
    /// window is queued and dropped (b2050 device 2026-12-06 10:01:10: the
    /// page answered `rows=0 hasMore=0`, 14 taps logged `queued reason=paging`,
    /// and the tap only replayed when the bound fired at 10:01:25.78).
    @discardableResult
    func loadOlder(anchorOrderSeq: Int? = nil) async -> Bool {
        guard let repository, isValid, !isLoadingHistory else { return false }
        // A history page only ever prepends, so a *changed first row* is the
        // page's signature. The row count was the first draft and it lied:
        // a live row appended at the newer edge while the read was in flight
        // also moves the count, and then an empty page reads as "arrived" and
        // its paging cycle pins until the 15 s bound again (the b2050 shape,
        // now only during a streaming turn).
        let firstBefore = timeline.first?.id
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            _ = try await repository.loadOlder(sessionId: id, anchorOrderSeq: anchorOrderSeq)
            return timeline.first?.id != firstBefore
        } catch {
            if isValid { failure = V2ClientFailure(error) }
            return false
        }
    }

    /// The reader returned to the newest edge of the held window; live creates
    /// follow again without waiting for an explicit latest page.
    func followLatest() {
        repository?.followLatest(sessionId: id)
    }

    /// The reader left the bottom while a local-first latest page was still
    /// reconciling; do not replace the window under a history reader.
    func cancelLatestReconcile() {
        repository?.cancelLatestReconcile(sessionId: id)
    }

    func loadLatest(authoritative: Bool = false) async {
        guard let repository, isValid, !isLoadingHistory else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do { _ = try await repository.loadLatest(sessionId: id, authoritative: authoritative) }
        catch { if isValid { failure = V2ClientFailure(error) } }
    }

    /// Whether a live turn can take a steering message.
    ///
    /// Running, a pending permission prompt and a pending question are all
    /// the same turn; the runtime holds the message until that step completes
    /// and the model reads it inside the turn. Stopping / pending / optimistic
    /// idle fall back to the queue. Attachments are a separate fact:
    /// `steerAcceptsAttachments`, declared by the runtime.
    var canSteerMessage: Bool {
        ComposerSteerGate.allows(
            status: runtime.state?.status,
            capabilityAllowed: runtime.allows("session.steer"),
            stopRequested: runtime.stopRequested,
            predictedIdle: runtime.predictedIdle,
            isValid: isValid)
    }

    /// Whether this runtime's steer path accepts attachments — the capability
    /// fact `session.steer.parameters.attachments`, declared by the runtime.
    /// Independent of the turn window (`canSteerMessage`) so the two answers
    /// stay owned by their own sources.
    var steerAcceptsAttachments: Bool {
        SteerAttachmentGate.allows(runtime.capabilities?.capability(id: "session.steer"))
    }

    /// How a draft leaves the composer while a turn runs.
    enum DraftDelivery {
        case send
        case steer
    }

    /// Explicit user action only. No outbox replay: clientMessageId correlates an echo
    /// but is not a promise of backend idempotency.
    @discardableResult func sendDraft(delivery: DraftDelivery = .send,
                                      upload: ((V2PendingMessage) async throws -> Void)? = nil) async -> V2PendingMessage? {
        blockedSendPendingID = nil
        guard let repository else {
            failure = V2ClientFailure(kind: .unavailable, message: String(localized: "Wait for the session to reconnect before sending."))
            return nil
        }
        switch delivery {
        case .send:
            guard canSend else {
                failure = V2ClientFailure(kind: .unavailable, message: String(localized: "Wait for the session to reconnect before sending."))
                return nil
            }
        case .steer:
            // A running turn takes text alone unless the runtime declares its
            // steer path accepts attachments (`session.steer.parameters.attachments`);
            // an Agent without `session.steer` falls back to the queue at the
            // view layer.
            guard canSteerMessage, composer.attachments.isEmpty || steerAcceptsAttachments else {
                failure = V2ClientFailure(kind: .unavailable, message: String(localized: "当前 Agent 无法引导正在运行的任务。"))
                return nil
            }
        }
        let content = draft
        let attachments = draftAttachmentIDs
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !composer.attachments.isEmpty else {
            failure = V2ClientFailure(V2BusinessError.emptyMessage)
            return nil
        }
        // Avoid a repeated tap while this exact draft's outcome remains unresolved.
        if let blocking = unresolvedPending(matching: content, localAttachmentIDs: composer.attachments.map(\.id)) {
            blockedSendPendingID = blocking.id
            return nil
        }
        let pending = V2PendingMessage(id: UUID().uuidString, content: content, attachmentIDs: attachments,
                                      localAttachmentIDs: composer.attachments.map(\.id), attachments: composer.attachments)
        pending.isSteer = delivery == .steer
        // Before `composer.clear()` below: the clear drops the provenance.
        pending.supersededPendingIDs = takeSupersededPendingIDs()
        attachmentPreviews.remember(pending.attachments, clientID: pending.id)
        pendingMessages.append(pending); awaitingReplyID = pending.id
        // Commit the local bubble and release the editor immediately. A failed
        // write restores this snapshot only if the user has not started a new draft.
        composer.clear(); draftAttachmentIDs = []
        repository.localWorkDidChange(sessionID: id)
        var didSubmit = false
        do {
            try await upload?(pending)
            guard isValid, !Task.isCancelled else { throw CancellationError() }
            attachmentPreviews.remember(pending.attachments, clientID: pending.id)
            // The staged bubble must be durable before the request leaves, but
            // only this session's archive needs writing, not every cached one.
            await repository.flushCache(sessionID: id)
            guard isValid, !Task.isCancelled else { throw CancellationError() }
            didSubmit = true
            switch delivery {
            case .send:
                _ = try await repository.send(sessionId: id, content: content, attachmentIDs: pending.attachmentIDs, clientMessageID: pending.id)
            case .steer:
                _ = try await repository.steer(sessionId: id, content: content, attachmentIDs: pending.attachmentIDs, clientMessageID: pending.id)
            }
            guard isValid else { return pending }
            pending.update(.accepted)
            clearDraft(ifMatching: pending)
            watchEcho(for: pending)
        } catch {
            guard isValid else { return pending }
            if awaitingReplyID == pending.id { awaitingReplyID = nil }
            let failure = V2ClientFailure(error)
            pending.update(!didSubmit || V2ClientFailure.isDefiniteWriteRejection(error) ? .rejected(failure) : .uncertain(failure))
            if pending.delivery == .confirmed { clearDraft(ifMatching: pending) }
            else {
                let rejected: Bool
                if case .rejected = pending.delivery { rejected = true } else { rejected = false }
                let restoresDraft = draft.isEmpty && composer.attachments.isEmpty && !composer.isComposing
                if restoresDraft {
                    draft = pending.content; composer.attachments = pending.attachments; draftAttachmentIDs = pending.attachmentIDs
                    pending.didRestoreDraft = true
                    draftRestoredFromPendingID = pending.id
                    // Only a definite rejection never reached the server: the
                    // draft is the single copy, so that bubble must leave the
                    // timeline. An uncertain write (timeout) keeps its record:
                    // it blocks an identical resend, a retry supersedes it, and
                    // the echo may still confirm it (core's no-replay contract).
                    if rejected {
                        pendingMessages.removeAll { $0.id == pending.id }
                    }
                }
                // The official restored-draft notice says the message came
                // back, not the transport error (pp 2026-12-05). Only a
                // definite rejection reached that state; a timeout may still
                // land, so it keeps core's transport copy.
                self.failure = restoresDraft && rejected
                    ? V2ClientFailure(kind: failure.kind,
                                      message: String(localized: "您的消息未能发送。消息内容已放回输入框中。"))
                    : failure
            }
        }
        repository.localWorkDidChange(sessionID: id)
        return pending
    }

    /// A live echo can be lost to a stalled socket; nothing re-reads the row,
    /// so the accepted bubble would spin without a nudge. The server already
    /// acknowledged the write, so the bubble stays "sending"; after the
    /// watchdog delay the page reads the newest window once and lets the echo
    /// retire the bubble. This is a display heal, never a delivery verdict —
    /// only a definite write failure becomes rejected/"not delivered". The
    /// old 60 s fallback demoted an accepted send to "uncertain" while a 10 MB
    /// latest page was still in flight (device 2026-11-01 17:06).
    private func watchEcho(for pending: V2PendingMessage) {
        let pendingID = pending.id
        let delay = echoWatchdogDelay
        let attempts = echoHealAttempts
        guard echoWatchdogs[pendingID] == nil else { return }
        echoWatchdogs[pendingID] = Task { @MainActor [weak self, weak pending] in
            defer { self?.echoWatchdogs[pendingID] = nil }
            for _ in 0..<attempts {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, let pending, self.isValid,
                      self.pendingMessages.contains(where: { $0.id == pending.id }),
                      pending.delivery == .accepted else { return }
                // The echo never reached the window through the live path;
                // read the server's newest window authoritatively instead of
                // the store's possibly-stale page. The deferred window keeps
                // this read bounded. A failed or invalidated read is retried
                // while the attempts remain; a successful one may also need a
                // second window if the echo was not in that page yet.
                _ = try? await self.repository?.loadLatest(sessionId: self.id, authoritative: true)
            }
        }
    }

    /// An explicit UI action may dismiss a reviewed outcome; it never resends it.
    func dismissPendingMessage(id: String) {
        pendingMessages.removeAll { $0.id == id && $0.delivery != .sending }
        if draftRestoredFromPendingID == id { draftRestoredFromPendingID = nil }
        repository?.localWorkDidChange(sessionID: self.id)
    }

    /// Reclaims a message the user stopped before the transcript echoed it.
    ///
    /// Device 2026-11-20 (`sess_Cc0s3Pq2p50tXw`): send, stop one second later,
    /// turn ends without the server ever writing the user row. The record stays
    /// `.accepted` forever, `isAwaitingReply` keeps the working row on screen
    /// and the optimistic bubble never leaves the timeline. Only `.sending` and
    /// `.accepted` records can be orphaned this way — a `.confirmed` one owns a
    /// transcript row — so those two get their payload handed back to the
    /// editor and their row dropped.
    ///
    /// Runs through `reclaimUnconfirmedPendingsAfterStop()` so an echo already
    /// in flight still resolves the record normally first. Like the official
    /// `TakeBack { returnsToField: true }`, a reclaimed record counts as never
    /// sent — an identical resend is deliberately not blocked; a late echo (the
    /// server did receive it) simply appears as a normal row.
    func reclaimUnconfirmedPendings() {
        // A steer is not reclaimable: once submitted it can be withdrawn only
        // by the runtime's own cancel control, and one stopped before it was
        // read stays queued for the next turn (probe 2026-11-21, CLI 2.1.316).
        // The interrupt response's `steerOutcomes` is the authority for those;
        // reclaiming here would restore the text and allow a resend while the
        // runtime still holds the message, which is exactly the duplicate this
        // path exists to avoid.
        let reclaimable = pendingMessages.filter {
            ($0.delivery == .sending || $0.delivery == .accepted) && !$0.isSteer
        }
        guard !reclaimable.isEmpty else { return }
        // Newest first: only the newest payload can go back into an empty
        // editor; older ones are dropped with it.
        for pending in reclaimable.reversed() {
            if draft.isEmpty && composer.attachments.isEmpty && !composer.isComposing {
                draft = pending.content
                composer.attachments = pending.attachments
                draftAttachmentIDs = pending.attachmentIDs
            }
            pendingMessages.removeAll { $0.id == pending.id }
            if awaitingReplyID == pending.id { awaitingReplyID = nil }
        }
        repository?.localWorkDidChange(sessionID: self.id)
    }

    /// Resolves steer bubbles from the interrupt response's `steerOutcomes`.
    ///
    /// The runtime is the only authority on a steer's fate: a queued steer can
    /// be withdrawn before the interrupt, may already have been taken into the
    /// stopped turn, or may have no verdict at all (older CLI). `withdrawn` is
    /// the official take-back — the text returns to the editor and the record
    /// leaves, so the user can re-send it without duplicating anything;
    /// `delivered` and `unknown` keep the record for the existing echo path.
    /// An outcome for an id this client no longer holds is ignored.
    func applySteerOutcomes(_ raw: JSONValue?) {
        guard let items = raw?.arrayValue else { return }
        var changed = false
        for item in items {
            guard let pendingID = item["clientMessageId"]?.stringValue,
                  let outcome = item["outcome"]?.stringValue,
                  let pending = pendingMessages.first(where: {
                      $0.id == pendingID && $0.isSteer
                  }) else { continue }
            guard outcome == "withdrawn" else { continue }
            if draft.isEmpty && composer.attachments.isEmpty && !composer.isComposing {
                draft = pending.content
                composer.attachments = pending.attachments
                draftAttachmentIDs = pending.attachmentIDs
                pendingMessages.removeAll { $0.id == pendingID }
            } else {
                // The editor already holds other work: never drop the
                // withdrawn text silently. Keep it visible as a rejected
                // record the user can read or dismiss.
                pending.update(.rejected(V2ClientFailure(
                    kind: .unavailable,
                    message: String(localized: "引导已撤回，未回到输入框：输入框已有内容。")
                )))
            }
            if awaitingReplyID == pendingID { awaitingReplyID = nil }
            if draftRestoredFromPendingID == pendingID {
                draftRestoredFromPendingID = nil
            }
            changed = true
        }
        if changed { repository?.localWorkDidChange(sessionID: id) }
    }

    /// A stop ends the window a steer was sent into. The steer itself may
    /// still be pending (withdrawn, delivered, or unknown), but it is no
    /// longer “awaiting a reply” from this turn — clearing this keeps the
    /// working row from spinning forever.
    func clearSteerAwaitingReply() {
        guard let waiting = awaitingReplyID,
              pendingMessages.contains(where: { $0.id == waiting && $0.isSteer })
        else { return }
        awaitingReplyID = nil
        repository?.localWorkDidChange(sessionID: id)
    }

    /// A server-side runtime recreation can mint a new instance id; a steer
    /// still waiting in the old CLI queue would have died with that process.
    /// Demote those records to the existing uncertain state so the user can
    /// remove and retry instead of waiting for an echo that will never come.
    ///
    /// This is only a defensive trigger: a plain connector restart does NOT
    /// change `runtimeId` (it is bound once when the device runtime is
    /// created), so the held row's long-press removal is the real escape
    /// hatch for that case.
    private func demoteHeldSteersAfterRuntimeChange() {
        let failure = V2ClientFailure(
            kind: .unavailable,
            message: String(localized: "上次发送的结果尚未确认，正在同步记录。请确认后再重试。")
        )
        var changed = false
        for pending in pendingMessages where pending.isSteer {
            switch pending.delivery {
            case .sending, .accepted:
                pending.update(.uncertain(failure))
                if awaitingReplyID == pending.id { awaitingReplyID = nil }
                changed = true
            case .confirmed, .uncertain, .rejected:
                continue
            }
        }
        if changed { repository?.localWorkDidChange(sessionID: id) }
    }

    /// The delayed form used after an acknowledged stop, following the
    /// official `TakeBack` semantics (CANONICAL/02-transcript-model.md §6,
    /// `part-s-code-session-store.md` §TakeBack: an already-posting message is
    /// taken back to the input field through the control request). The echo of
    /// a delivered message rides the same stream as the turn-end frame, so a
    /// settled runtime without an echo means the row will never come. Bounded
    /// so a missing state frame cannot keep the row forever.
    func reclaimUnconfirmedPendingsAfterStop() async {
        // Cheap gate first: a normal open has nothing to reconcile and must
        // not pay the authoritative read below. Steers are excluded: only the
        // runtime's `steerOutcomes` may resolve them (see reclaim below).
        guard pendingMessages.contains(where: {
            ($0.delivery == .sending || $0.delivery == .accepted) && !$0.isSteer
        }) else { return }
        let deadline = Date().addingTimeInterval(5)
        while isValid, Date() < deadline, runtime.state?.status.isTurnInFlight == true {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard isValid else { return }
        // The official take-back resolves against the control request's reply;
        // the closest client-side equivalent is one authoritative read of the
        // newest window before declaring the record orphaned.
        _ = try? await repository?.loadLatest(sessionId: id, authoritative: true)
        guard isValid else { return }
        reclaimUnconfirmedPendings()
    }

    /// The unresolved record that makes sending this exact draft again unsafe.
    /// A definite rejection never blocks: the user already knows it failed and
    /// retrying is the intended next step.
    ///
    /// The identity is the text plus the composer's *local* attachment ids.
    /// Server-side ids cannot answer this: `draftAttachmentIDs` only tracks
    /// completed uploads and is not updated when the composer adds or removes
    /// an attachment, so comparing it would both miss real duplicates and block
    /// a message the user just changed.
    private func unresolvedPending(matching content: String, localAttachmentIDs: [String]) -> V2PendingMessage? {
        pendingMessages.first {
            $0.content == content
                && $0.localAttachmentIDs == localAttachmentIDs
                && $0.blocksRepeatSend
        }
    }

    /// Consumes the restore provenance for the send about to start. The chain
    /// travels with the new record, so confirming it retires every record the
    /// user already resolved by re-sending — including the edited-retry case
    /// where the text no longer matches the record exactly.
    ///
    /// Contract: callers consume this **before** `composer.clear()`, because
    /// that clear fires `onTextBecameEmpty` and drops the provenance. An
    /// emptied editor abandons the retry (see the callback in `init`); an edit
    /// that replaces the whole text without passing through empty still counts
    /// as a retry and keeps the provenance — a declared tradeoff, since the
    /// alternative (comparing text similarity) invents a rule the user cannot
    /// see.
    private func takeSupersededPendingIDs() -> [String] {
        guard let origin = draftRestoredFromPendingID else { return [] }
        draftRestoredFromPendingID = nil
        guard let record = pendingMessages.first(where: { $0.id == origin }), record.isSupersedable else {
            return []
        }
        return [origin] + record.supersededPendingIDs
    }

    func update(_ observation: V2SessionObservation, network: V2NetworkStatus) {
        guard isValid else { return }
        let data = observation.data
        if metadata != data?.session { metadata = data?.session }
        if connection != observation.connection { connection = observation.connection }
        if self.network != network { self.network = network }
        if failure != observation.error { failure = observation.error }
        if recoveryNotice != observation.recoveryNotice { recoveryNotice = observation.recoveryNotice }
        if acknowledgedNotifications != observation.acknowledgedNotifications {
            acknowledgedNotifications = observation.acknowledgedNotifications
        }
        let previousRuntimeID = runtime.state?.runtimeId
        runtime.update(data, connection: connection)
        // A changed runtime instance id is a runtime recreation, not a plain
        // reconnect: a steer queued in the old process is gone.
        if let previousRuntimeID,
           let appliedRuntimeID = runtime.state?.runtimeId,
           previousRuntimeID != appliedRuntimeID {
            demoteHeldSteersAfterRuntimeChange()
        }
        // A steer left waiting when its turn ends (naturally or by stop) is
        // not awaiting a reply from this turn; clear the working-row gate.
        if runtime.state?.status.isTurnInFlight != true,
           let waiting = awaitingReplyID,
           pendingMessages.first(where: { $0.id == waiting })?.isSteer == true {
            awaitingReplyID = nil
        }
        notices.update(runtime.notices, sessionID: id)
        if hasOlderItems != (data?.hasOlderItems ?? false) { hasOlderItems = data?.hasOlderItems ?? false }
        if localOlderAvailable != (data?.localOlderAvailable ?? false) {
            localOlderAvailable = data?.localOlderAvailable ?? false
        }
        if hasNewerItems != (data?.hasNewerItems ?? false) { hasNewerItems = data?.hasNewerItems ?? false }
        if windowExcludesAgentChildren != (data?.windowExcludesAgentChildren ?? false) {
            windowExcludesAgentChildren = data?.windowExcludesAgentChildren ?? false
        }
        let activeCards = data?.activeAgentCards ?? []
        if activeAgentCards != activeCards { activeAgentCards = activeCards }
        // A streamed token updates one existing row. Keep the id index across
        // ticks and only republish the array when membership or order changed.
        let items = data?.items ?? []
        var rows: [V2TimelineItemModel] = []
        rows.reserveCapacity(items.count)
        var orderChanged = items.count != timeline.count
        // Stopped turns whose tool rows may still move under the user's eyes.
        // Read once per apply (the cache is cleared at the end of this method).
        let stoppedTurnIDs = Set(interruptedTurns.compactMap(\.turnID))
        var postStopChanges: [(item: V2TimelineItem, previous: V2TimelineItemStatus?)] = []
        for (index, item) in items.enumerated() {
            if item.type == .tool, !stoppedTurnIDs.isEmpty,
               let turnID = item.turnId, stoppedTurnIDs.contains(turnID) {
                let previousStatus = rowsByID[item.id]?.value.status
                if previousStatus != item.status {
                    postStopChanges.append((item, previousStatus))
                }
            }
            let row: V2TimelineItemModel
            if let existing = rowsByID[item.id] {
                row = existing
                existing.update(item)
            } else {
                row = V2TimelineItemModel(item)
                rowsByID[item.id] = row
            }
            if !orderChanged, timeline[index] !== row { orderChanged = true }
            rows.append(row)
        }
        // Status changes of rows already on screen are always recorded. A first
        // appearance is only interesting when it is a genuinely late row, not
        // the bulk replay of historical tool rows a load produces.
        let lateAppearanceCount = postStopChanges.reduce(0) {
            $0 + ($1.previous == nil ? 1 : 0)
        }
        let recordLateAppearances = lateAppearanceCount <= Self.postStopLateAppearanceLimit
        for change in postStopChanges where change.previous != nil || recordLateAppearances {
            recordPostStopToolChange(change.item, from: change.previous)
        }
        if orderChanged {
            timeline = rows
            rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        }
        // A row update may add or remove `turnInterrupted`; the merged marker
        // cache is derived from those rows and the local marker list.
        cachedInterruptedTurns = nil
        // Reconcile authoritative echoes against both the optimistic bubbles and
        // the send queue. A queued message in flight has a sendQueue row but no
        // pending bubble, so gating on `pendingMessages` alone would skip a
        // queue echo that only arrives through a bulk read (hydrate / reconnect
        // catch-up / paging) and leave the head stuck until the stale timeout.
        if !pendingMessages.isEmpty || !sendQueue.items.isEmpty {
            for item in items { confirmEcho(item) }
        }
        if let id = awaitingReplyID, let data {
            let agentStarted = data.liveStateIsFresh && [.running, .waiting, .pending, .error].contains(data.state?.status ?? .unknown)
            let user = data.items.first { $0.role == .user && $0.source["clientMessageId"]?.stringValue == id }
            let hasReply = user.map { user in data.items.contains { $0.orderSeq > user.orderSeq && $0.role != .user && $0.type != .turnStart } } ?? false
            if agentStarted || hasReply { awaitingReplyID = nil }
        }
        // Live facts or a fresh timeline may have opened every drain gate; the
        // queue takes its turn here rather than on a timer.
        evaluateSendQueue()
    }

    /// Acknowledges the self-heal disclosure after the view has shown it. The
    /// notice is one-shot: clearing the model field — and, through the
    /// repository, the entry behind it — means re-entering the session page
    /// does not replay a notice already disclosed, while
    /// `snapshotRecoveryCount` keeps counting so a later rebuild still
    /// publishes a fresh, higher-numbered payload that opens once more.
    func clearRecoveryNotice() {
        recoveryNotice = nil
        repository?.clearRecoveryNotice(sessionId: id)
    }

    /// Records a notification as acknowledged within its current open episode
    /// once the user has closed its toast. The notice is one-shot per episode:
    /// writing the id through to the repository means re-entering the session
    /// page — or relaunching — cannot replay a notice already closed in this
    /// episode, while the next episode at the same id surfaces once more (the
    /// acknowledgement is dropped when the notice leaves the open set).
    func acknowledgeNotification(noticeId: String) {
        repository?.acknowledgeNotification(sessionId: id, noticeId: noticeId)
    }

    func confirmEcho(_ item: V2TimelineItem) {
        guard item.sessionId == id, item.type == .message, item.role == .user,
              let clientID = item.source["clientMessageId"]?.stringValue else { return }
        if let pending = pendingMessages.first(where: { $0.id == clientID }) {
            pending.update(.confirmed)
            clearDraft(ifMatching: pending)
            let superseded = Set(pending.supersededPendingIDs)
            pendingMessages.removeAll { $0.id == clientID || superseded.contains($0.id) }
        }
        // A queued message reconciles the same way: the authoritative echo
        // removes its row (the rest slide up) and releases the next message.
        if let queued = sendQueue.items.first(where: { $0.id == clientID }) {
            let superseded = Set(queued.supersededPendingIDs)
            if !superseded.isEmpty {
                pendingMessages.removeAll { superseded.contains($0.id) }
            }
            sendQueue.remove(id: clientID)
            awaitingEchoSince = nil
            if awaitingReplyID == clientID { awaitingReplyID = nil }
            localWorkDidChange()
        }
    }

    /// Publishes one live receive pulse. Every call carries a fresh id; two
    /// calls in the same render cycle may coalesce, so the orb sees the newest
    /// pulse of the batch rather than one animation per arrival.
    func noteIncomingPulse(_ pulse: OrbPulse) {
        incomingPulse = pulse
    }

    var isLocalCreation: Bool { id.hasPrefix("local:") }
    func stage(_ pending: V2PendingMessage) {
        guard isValid else { return }
        // Remember the previews on every stage, including the re-stage after a
        // creation's uploads are bound: the store must learn the server file
        // ids or the bubble loses the preview it already showed while the
        // entry was local (LocalRestorationTests caught this on the rename).
        attachmentPreviews.remember(pending.attachments, clientID: pending.id)
        guard !pendingMessages.contains(where: { $0.id == pending.id }) else { return }
        pendingMessages.append(pending)
        repository?.localWorkDidChange(sessionID: id)
    }
    func restoreDraft(from pending: V2PendingMessage) -> Bool {
        guard isValid else { return false }
        // "Return to editing" is also offered while the failed send's own
        // payload sits in the editor (its usual state); refusing that case
        // leaves the button dead for the record it belongs to.
        let sameAsRecord = composer.text == pending.content
            && composer.attachments.map(\.id) == pending.localAttachmentIDs
        guard composer.text.isEmpty || sameAsRecord else { return false }
        // Same repair as a restored archive: a pending record may carry the
        // oversized text an older build let into the editor.
        let restoredDraft = LongMessageAttachmentPolicy.sanitizeRestoredDraft(
            pending.content, existingAttachmentCount: pending.attachments.count)
        draft = restoredDraft.text
        composer.attachments = pending.attachments
        if let attachment = restoredDraft.attachment { composer.attachments.append(attachment) }
        draftAttachmentIDs = pending.attachmentIDs
        if restoredDraft.didSanitize {
            ClientDiagnosticsLog.shared.record(kind: "composer.draft.restore", detail: [
                "characters": String(pending.content.count),
                "keptText": String(restoredDraft.text.count),
                "attachment": restoredDraft.attachment == nil ? "no" : "yes",
                "source": "pending",
            ], dedupe: false)
        }
        pending.didRestoreDraft = true
        draftRestoredFromPendingID = pending.id
        composer.isFocused = true
        repository?.draftDidChange(sessionID: id)
        return true
    }

    func restoreLocal(_ archive: V2SessionArchive, subAgentActivity cachedActivity: [String: [V2TimelineItem]] = [:]) {
        // The activity cache is read-only content, independent of the
        // local-work guard below: seed it even when a draft or queue write
        // raced the disk read, so the panel can show it offline. The rows are
        // already decoded by the store actor.
        if !cachedActivity.isEmpty { subAgentActivity.restore(cachedActivity) }
        // The notice list is read-only history, not local work; restore it
        // even when a draft/queue write raced the disk read.
        localInterruptedTurns = archive.interruptedTurns ?? []
        cachedInterruptedTurns = nil
        guard isValid, !hasLocalWork else { return }
        if let previews = archive.previews { attachmentPreviews.restore(previews) }
        // An archived draft from a build that let a huge paste through must
        // not be handed back to TextKit verbatim: that is a launch-time
        // watchdog kill that repeats on every launch (2026-11-22 b1485).
        let restoredDraft = LongMessageAttachmentPolicy.sanitizeRestoredDraft(
            archive.draft, existingAttachmentCount: archive.draftAttachments.count)
        draft = restoredDraft.text
        composer.attachments = archive.draftAttachments
        if let attachment = restoredDraft.attachment { composer.attachments.append(attachment) }
        if restoredDraft.didSanitize {
            ClientDiagnosticsLog.shared.record(kind: "composer.draft.restore", detail: [
                "characters": String(archive.draft.count),
                "keptText": String(restoredDraft.text.count),
                "attachment": restoredDraft.attachment == nil ? "no" : "yes",
            ], dedupe: false)
        }
        draftAttachmentIDs = archive.draftAttachments.compactMap { $0.uploaded?.fileId }
        pendingMessages = archive.pending.map { value in
            let pending = V2PendingMessage(id: value.id, content: value.content, attachmentIDs: value.attachmentIDs,
                localAttachmentIDs: value.attachments.map(\.id), attachments: value.attachments)
            // The dashed "waiting outside the transcript" face and the steer
            // status copy both derive from this flag.
            pending.isSteer = value.steer ?? false
            let failure = V2ClientFailure(kind: .unavailable, message: value.error ?? String(localized: "上次发送的结果尚未确认，正在同步记录。请确认后再重试。"))
            pending.update(value.rejected ? .rejected(failure) : .uncertain(failure))
            pending.supersededPendingIDs = value.superseded ?? []
            attachmentPreviews.remember(value.attachments, clientID: value.id)
            return pending
        }
        // A draft that came back from an unresolved record keeps its retry
        // provenance across the relaunch, so the edited retry still retires the
        // record once its echo lands. An emptied draft means the user moved on.
        draftRestoredFromPendingID = archive.draft.isEmpty ? nil : archive.draftOriginPendingID
        // Only never-submitted messages are stored as `queued` (see the archive
        // assembly): restoring them re-arms the queue, which is legal because a
        // queued item was never sent, so no unconfirmed write is being replayed.
        if let queued = archive.queued {
            for value in queued { attachmentPreviews.remember(value.attachments, clientID: value.id) }
            sendQueue.replaceAll(queued.map { value in
                let item = V2QueuedMessage(id: value.id, content: value.content,
                    attachments: value.attachments, state: .queued)
                item.supersededPendingIDs = value.superseded ?? []
                return item
            })
        }
    }

    func invalidate() {
        runtime.update(nil, connection: .inactive)
        queueDrainTask?.cancel(); queueDrainTask = nil
        awaitingEchoSince = nil
        sendQueue.replaceAll([])
        metadata = nil; timeline = []; rowsByID = [:]; pendingMessages = []; awaitingReplyID = nil; localInterruptedTurns = []; cachedInterruptedTurns = nil; draft = ""; draftAttachmentIDs = []
        draftRestoredFromPendingID = nil; blockedSendPendingID = nil
        activeAgentCards = []; recoveryNotice = nil; acknowledgedNotifications = V2NotificationAcknowledgements()
        composer.invalidate()
        attachmentPreviews.clear()
        subAgentActivity.cancel()
        notices.clear()
        connection = .inactive; isValid = false; repository = nil
    }

    /// The original bytes of an attachment still held locally — an optimistic
    /// send in flight, or a message waiting in the queue. The projection only
    /// carries the `local:` file id (no `openUrl`), so a bubble tap on such an
    /// image cannot reach the server; the full-resolution data lives on the
    /// pending/queued `ChatAttachment` and this is the bridge back to it.
    /// Matching is by the content's `fileId`, exactly the `local:<uuid>` the
    /// store minted; nil once the upload bound a server id (the content's
    /// fileId is then `file_…`) or when nothing local matches.
    func localImageData(for content: V2AttachmentContent) -> Data? {
        guard let fileId = content.fileId, fileId.hasPrefix("local:") else { return nil }
        if let data = pendingMessages.lazy.compactMap({ message in
            message.attachments.first { "local:\($0.id)" == fileId }?.data
        }).first { return data }
        return sendQueue.items.lazy.compactMap { item in
            item.attachments.first { "local:\($0.id)" == fileId }?.data
        }.first
    }

    /// The routing decision for a bubble tap on an attachment: an image whose
    /// original is still held locally (no `openUrl` yet, and local bytes in
    /// hand) opens the instant viewer straight on those bytes. Returns nil for
    /// everything else — non-images, uploaded images with a URL, and local
    /// images nothing matches — so the caller falls through to the existing
    /// paths. A pure predicate so the view and its tests read the same rule.
    func localImageRoute(for content: V2AttachmentContent) -> Data? {
        guard content.isImage, content.openUrl == nil else { return nil }
        return localImageData(for: content)
    }

    private func clearDraft(ifMatching pending: V2PendingMessage) {
        if pending.didRestoreDraft, draft == pending.content && draftAttachmentIDs == pending.attachmentIDs,
           composer.attachments.map(\.id) == pending.localAttachmentIDs {
            composer.clear(); draftAttachmentIDs = []
        }
    }
}

/// Merges the two sources of "this turn was stopped": a marker this client
/// recorded from the live ack, and the durable flag the connector stamps on
/// the turn's last main row (`content.turnInterrupted`). The server one wins
/// on a shared turn id because it is what a relaunched app, another device and
/// a history rebuild will read; the local one remains the fallback for turns
/// produced before the connector learned to stamp them.
nonisolated enum InterruptedTurnMarkers {
    static let contentKey = "turnInterrupted"

    /// Whether the cold-open recovery may anchor a new local marker.
    ///
    /// `existing` is the merged view (local ack markers plus durable flags),
    /// and the timeline guard is deliberately not "a marker for this turn
    /// exists": the runtime state names no turn, so `last` may be a newer
    /// prompt's row, which no per-turn comparison can rule out. Once any
    /// durable marker is present the fact is represented and the fallback
    /// must stand down; it exists only for connectors that never stamped.
    static func authoritativeAnchor(
        timeline: [V2TimelineItem],
        existing: [V2InterruptedTurnMarker],
        isIdleInterrupt: Bool
    ) -> V2InterruptedTurnMarker? {
        guard isIdleInterrupt,
              !hasDurableMarker(in: timeline),
              let last = lastMainItem(in: timeline),
              !existing.contains(where: {
                  $0.anchorItemID == last.id
                      || ($0.turnID != nil && $0.turnID == last.turnId)
              })
        else { return nil }
        return V2InterruptedTurnMarker(anchorItemID: last.id, turnID: last.turnId)
    }

    static func hasDurableMarker(in timeline: [V2TimelineItem]) -> Bool {
        timeline.contains { $0.raw["content"]?[contentKey]?.boolValue == true }
    }

    private static func lastMainItem(in timeline: [V2TimelineItem]) -> V2TimelineItem? {
        // Sub-agent child rows live in the same array but not in the chat
        // timeline; anchoring on one would never find a row to sit after.
        timeline.last { $0.raw["content"]?["parentItemId"] == nil }
    }

    static func merge(local: [V2InterruptedTurnMarker],
                      timeline: [V2TimelineItem]) -> [V2InterruptedTurnMarker] {
        var merged = validLocal(local, in: timeline)
        var indexByTurn: [String: Int] = [:]
        for (index, marker) in merged.enumerated() {
            if let turnID = marker.turnID { indexByTurn[turnID] = index }
        }
        for item in timeline where item.raw["content"]?[contentKey]?.boolValue == true {
            let marker = V2InterruptedTurnMarker(anchorItemID: item.id, turnID: item.turnId)
            if let turnID = marker.turnID, let index = indexByTurn[turnID] {
                merged[index] = marker
                continue
            }
            if !merged.contains(where: { $0.anchorItemID == marker.anchorItemID }) {
                if let turnID = marker.turnID { indexByTurn[turnID] = merged.count }
                merged.append(marker)
            }
        }
        return merged
    }

    /// Drops archived markers that provably never anchored a stopped turn.
    ///
    /// A user row is its turn's *first* row, so if the same turn has any later
    /// main row, that user row cannot be the stopped turn's last row: the
    /// marker was written by an ack or cold-open recovery that read the tail
    /// after the next prompt had landed (device 2026-11-14, one stop → two
    /// cards). A genuinely empty stopped turn keeps its user-row anchor
    /// because nothing follows it, and markers whose anchor is outside the
    /// loaded window are left alone — absence is not proof.
    private static func validLocal(
        _ local: [V2InterruptedTurnMarker],
        in timeline: [V2TimelineItem]
    ) -> [V2InterruptedTurnMarker] {
        local.filter { marker in
            guard let turnID = marker.turnID,
                  let index = timeline.firstIndex(where: { $0.id == marker.anchorItemID }),
                  timeline[index].role == .user
            else { return true }
            return !timeline[(index + 1)...].contains {
                $0.turnId == turnID && $0.raw["content"]?["parentItemId"] == nil
            }
        }
    }
}
