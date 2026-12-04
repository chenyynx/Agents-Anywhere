import Foundation

nonisolated struct V2DashboardArchive: Codable {
    struct Page: Codable { let scope: V2SessionListScope; let info: V2SessionPageInfo }
    let connectors: [V2Connector]
    let projects: [V2Project]
    let sessions: [V2SessionMeta]
    let pages: [Page]
    var firstPageIDs: Set<String>? = nil
    var extendedScopes: Set<V2SessionListScope>? = nil
    struct Membership: Codable { let scope: V2SessionListScope; let ids: Set<String> }
    var projectMemberships: [Membership]? = nil
}

/// One turn the user stopped, anchored to its last main-agent row. Persisted
/// in the session archive so the interrupted-response notice survives a
/// relaunch (pp 2026-11-14); the wire rows cannot carry the cause (an
/// interrupted tool lands `failed`, an interrupted thinking block `done`).
nonisolated struct V2InterruptedTurnMarker: Codable, Equatable, Sendable {
    let anchorItemID: String
    let turnID: String?
}

nonisolated struct V2SessionArchive: Codable {
    struct Pending: Codable {
        let id: String
        let content: String
        let attachmentIDs: [String]
        let attachments: [ChatAttachment]
        let error: String?
        let rejected: Bool
        /// The unresolved records this one replaced (see
        /// `V2PendingMessage.supersededPendingIDs`). Persisted so a relaunch
        /// does not strand the tail bubble after an edited retry. Optional:
        /// archives written before this field existed decode without it.
        var superseded: [String]? = nil
        /// A steer waiting outside the transcript draws the queue's dashed
        /// outline and carries the steer status copy; both have to survive a
        /// relaunch. Optional: archives written before this field existed
        /// decode without it.
        var steer: Bool? = nil
    }
    /// A queued message that was never put on the wire. Only never-sent items
    /// are stored as `queued`: an item mid-send (`sending`/`awaitingEcho`) may
    /// already have reached the server, so it is demoted to a `Pending` record
    /// instead (see `init`) and never auto-replayed.
    struct Queued: Codable {
        let id: String
        let content: String
        let attachmentIDs: [V2AttachmentID]
        let attachments: [ChatAttachment]
        /// See `Pending.superseded`.
        var superseded: [String]? = nil
    }
    let session: V2SessionMeta
    /// The last **idle** runtime state this client saw, so a cold launch can
    /// judge the cached turn from the cached rows instead of waiting for the
    /// first live read (pp 2026-11-24: the footer appeared only after the
    /// post-launch sync, ~1.7 s). Restoring it never marks it fresh; the
    /// footer's coverage rule still decides whether it may seal. Optional:
    /// archives written before this field existed decode without it.
    var state: V2RuntimeState? = nil
    /// A turn in flight when the archive was written, kept apart from `state`
    /// so nothing that trusts the archived state (the footer's saved open
    /// state, the cold open's state read) ever reads it. A relaunch within
    /// `liveStateRestoreWindow` restores it as stale facts, so the page comes
    /// back in the pose the reader left it in until the open's live read
    /// settles it (pp 2026-12-02: after a reinstall the live step row
    /// settled first and the reply landed a moment later). Optional: archives
    /// written before this field existed decode without it.
    var liveState: V2RuntimeState? = nil
    var liveStateSavedAt: Date? = nil
    var items: [JSONValue]
    let cursor: String
    var hasOlderItems: Bool
    let hasNewerItems: Bool
    let draft: String
    let draftAttachments: [ChatAttachment]
    let pending: [Pending]
    /// The outbound queue, if any. Optional: archives written before this field
    /// existed decode without it.
    var queued: [Queued]? = nil
    var previews: ChatAttachmentStore.Archive? = nil
    /// The recovery diagnostics the session last carried, so a failure that
    /// outlives a relaunch is still on record. Optional: archives written
    /// before this field existed decode without it.
    var recoveryDiagnostics: [V2SessionRecoveryDiagnostic]? = nil
    /// The notification acknowledgements the session had recorded, so closing
    /// a notification toast stays one-shot across a relaunch. Optional: bytes
    /// written before this field existed decode without it.
    var acknowledgedNotifications: V2NotificationAcknowledgements? = nil
    /// Whether the archived window was read with `excludeAgentChildren`. It has
    /// to survive the relaunch: a restored main-only window has no child rows,
    /// and without the flag the panel would read the card's own row as loaded
    /// content and render a silent empty activity area. Optional: archives
    /// written before this field existed decode without it.
    var excludesAgentChildren: Bool? = nil
    /// Whether the archived window was read with `deferActivity`. Restoring it
    /// keeps a deferred window from being mistaken for a pre-feature one and
    /// re-fetched on every open. Optional: archives written before this field
    /// existed decode without it, which reads as `false` (the open-time repair
    /// asks the server once and records the answer).
    var deferredActivity: Bool? = nil
    /// The child rows the SubAgent panel fetched per card (C3 offline cache),
    /// bounded by `SubAgentActivityLimits`. Optional: archives written before
    /// this field existed decode without it.
    var subAgentActivity: [String: [JSONValue]]? = nil
    /// The turns the user stopped, so their interrupted-response notices
    /// survive a relaunch. Optional: archives written before this field
    /// existed decode without it.
    var interruptedTurns: [V2InterruptedTurnMarker]? = nil
    /// The unresolved record the current draft was restored from, so a
    /// relaunched app still retires it when the edited retry is confirmed.
    /// Optional: archives written before this field existed decode without it.
    var draftOriginPendingID: String? = nil

    @MainActor init(data: V2SessionData, model: V2SessionModel) {
        session = data.session
        // Only an idle state without an error means anything across a
        // relaunch. A turn in flight at kill time has moved on by definition;
        // restoring "running" would paint a working row and gate the composer
        // on facts that are no longer true. A restored error would re-show a
        // notice the session may already have cleared. The footer only needs
        // the idle state to seal a finished turn.
        state = data.state.flatMap { state in
            guard state.status == .idle, state.error == nil else { return nil }
            return state
        }
        if let live = data.state, live.status.isTurnInFlight, live.error == nil {
            liveState = live
            liveStateSavedAt = Date()
        }
        items = data.items.map(\.raw); cursor = data.cursor
        hasOlderItems = data.hasOlderItems; hasNewerItems = data.hasNewerItems
        excludesAgentChildren = data.windowExcludesAgentChildren ? true : nil
        deferredActivity = data.windowDeferredActivity ? true : nil
        let activity = model.subAgentActivity.archived()
        subAgentActivity = activity.isEmpty ? nil : activity
        previews = model.attachmentPreviews.archived()
        draft = model.draft; draftAttachments = model.composer.attachments.map { $0.archived() }
        var storedPending = model.pendingMessages.filter { $0.delivery != .confirmed }.map { value in
            let error: String?; let rejected: Bool
            switch value.delivery {
            case .rejected(let failure): error = failure.message; rejected = true
            case .uncertain(let failure): error = failure.message; rejected = false
            default: error = nil; rejected = false
            }
            return Pending(id: value.id, content: value.content, attachmentIDs: value.attachmentIDs,
                attachments: value.attachments.map { $0.archived() }, error: error, rejected: rejected,
                superseded: value.supersededPendingIDs.isEmpty ? nil : value.supersededPendingIDs,
                steer: value.isSteer ? true : nil)
        }
        // Split the queue by certainty. A waiting, fully-uploaded message never
        // left the client, so it is safe to re-arm on restore. Anything already
        // on the wire — mid-send, awaiting its echo, or still uploading — may
        // have reached the server, so it is demoted to an uncertain Pending
        // record and is never sent again automatically.
        // PendingSendStack: a message queued offline skips its uploads on
        // purpose until the path is back, so a `.queued` item with uploads
        // still to do never left the client either (an upload is not a send;
        // the drain sends only after every upload landed). It is stored as
        // queued and re-armed; the open's `completeQueuedUploads` finishes the
        // uploads from the archived local bytes. Kill switch off: as before.
        let keepsIncompleteUploads = PendingSendStack.enabled
        var storedQueued: [Queued] = []
        for item in model.sendQueue.items {
            if item.state == .queued, item.isUploadComplete || keepsIncompleteUploads {
                storedQueued.append(Queued(id: item.id, content: item.content,
                    attachmentIDs: item.attachmentIDs, attachments: item.attachments.map { $0.archived() },
                    superseded: item.supersededPendingIDs.isEmpty ? nil : item.supersededPendingIDs))
            } else if !storedPending.contains(where: { $0.id == item.id }) {
                // The drain stages the same id as a pending bubble; that
                // record already owns the durable "may have reached the
                // server" copy. Writing the queue row too would restore two
                // bubbles with one id after a relaunch.
                storedPending.append(Pending(id: item.id, content: item.content,
                    attachmentIDs: item.attachmentIDs, attachments: item.attachments.map { $0.archived() },
                    error: nil, rejected: false,
                    superseded: item.supersededPendingIDs.isEmpty ? nil : item.supersededPendingIDs))
            }
        }
        pending = storedPending
        queued = storedQueued.isEmpty ? nil : storedQueued
        // Only the markers this client observed itself. Server-derived
        // markers come back from the timeline on every open, and persisting
        // them would resurrect a notice after a server-side correction.
        interruptedTurns = model.localInterruptedTurns.isEmpty ? nil : model.localInterruptedTurns
        draftOriginPendingID = model.draft.isEmpty ? nil : model.draftRestoredFromPendingID
    }

    /// The archived state is a cache, not a live fact: the projection keeps
    /// it but never marks it fresh, so the footer's coverage rule still has
    /// to accept it. It must also belong to the runtime the session points at
    /// — a runtime switch leaves the old state behind, and feeding it back
    /// would show another runtime's status.
    private var restorableState: V2RuntimeState? {
        guard let state, state.sessionId == session.id,
              (state.runtimeId ?? state.runtime) == session.effectiveRuntimeId else { return nil }
        return state
    }

    /// How long an archived in-flight turn still describes what the reader
    /// last saw. Matches the foreground keep window of the working row.
    static let liveStateRestoreWindow: TimeInterval = 30 * 60

    /// The in-flight state to show as stale until the open's live read, or
    /// nil when it is too old or belongs to another runtime.
    private func restorableLiveState(at date: Date) -> V2RuntimeState? {
        guard let liveState, let liveStateSavedAt,
              date.timeIntervalSince(liveStateSavedAt) < Self.liveStateRestoreWindow,
              date >= liveStateSavedAt,
              liveState.sessionId == session.id,
              (liveState.runtimeId ?? liveState.runtime) == session.effectiveRuntimeId
        else { return nil }
        return liveState
    }

    @MainActor func projection(maximumItems: Int, now: @escaping () -> Date = Date.init) throws -> V2SessionProjection {
        // Lossy, like every wire collection of items: a stored row that no
        // longer decodes (older payload missing a now-required field) is dropped
        // instead of failing the whole cache restore — the same "a single
        // malformed row must never cost the open" rule as the wire path.
        projection(
            items: items.compactMap { try? JSONDecoder().decode(V2TimelineItem.self, from: JSONEncoder().encode($0)) },
            maximumItems: maximumItems, now: now,
        )
    }

    @MainActor func projection(items decoded: [V2TimelineItem], maximumItems: Int, now: @escaping () -> Date = Date.init) -> V2SessionProjection {
        let empty = V2RuntimeCapabilitySnapshot(revision: 0, capabilities: [])
        let snapshot = V2SessionSnapshot(session: session,
            state: restorableState ?? restorableLiveState(at: now()),
            timeline: .init(items: decoded, nextSeq: V2SessionProjection.sequence(cursor), hasMore: hasOlderItems),
            approvals: [], notices: [], effectiveCapabilities: empty, runtimeCapabilities: empty,
            catalogs: [:], eventCursor: cursor, serverTime: "",
            excludesAgentChildren: excludesAgentChildren ?? false,
            deferredActivity: deferredActivity)
        return V2SessionProjection(archive: snapshot, hasNewerItems: hasNewerItems, maximumItems: maximumItems, now: now)
    }
}

extension V2SessionArchive {
    /// The archive without its timeline rows. This is the value the row store
    /// keeps beside `timeline_items`; user work (draft/pending/queue) must
    /// survive even when cached rows are evicted.
    nonisolated func withoutItems() -> V2SessionArchive {
        var copy = self
        copy.items = []
        return copy
    }

    /// A full snapshot: every row is decoded lossily so one malformed row
    /// cannot fail the whole session. Used for the lazy JSON import and for
    /// a row-diff save whose base generation is stale (rows were evicted or
    /// cleared since the caller's last save).
    nonisolated func timelineSnapshot(now: Date = Date()) -> TimelineSnapshot {
        var rows: [TimelineRow] = []
        rows.reserveCapacity(items.count)
        for raw in items {
            guard let item = try? V2TimelineItem(json: raw),
                  let payload = try? JSONEncoder().encode(raw) else { continue }
            rows.append(TimelineRow(id: item.id, orderSeq: item.orderSeq,
                                    updatedSeq: item.updatedSeq, payload: payload))
        }
        return makeTimelineSnapshot(rows: rows, deletedRowIDs: [], now: now)
    }

    /// A row-diff snapshot: only the rows that changed since the last
    /// successful save, plus the rows proven deleted. The metadata half
    /// (cursor, state, drafts) is always complete.
    nonisolated func deltaTimelineSnapshot(changedRows: [V2SessionRowChange],
                                           deletedRowIDs: [String],
                                           now: Date = Date()) -> TimelineSnapshot {
        var rows: [TimelineRow] = []
        rows.reserveCapacity(changedRows.count)
        for change in changedRows {
            guard let payload = try? JSONEncoder().encode(change.raw) else { continue }
            rows.append(TimelineRow(id: change.id, orderSeq: change.orderSeq,
                                    updatedSeq: change.updatedSeq, payload: payload))
        }
        return makeTimelineSnapshot(rows: rows, deletedRowIDs: deletedRowIDs, now: now)
    }

    /// `cacheBytes` here is only a first estimate; the database recomputes
    /// it from the stored rows in the same transaction.
    private nonisolated func makeTimelineSnapshot(rows: [TimelineRow], deletedRowIDs: [String],
                                                  now: Date) -> TimelineSnapshot {
        var cacheBytes = rows.reduce(Int64(0)) { $0 + Int64($1.payload.count) }
        let stateBlob = (try? JSONEncoder().encode(withoutItems())) ?? Data()
        if let activity = subAgentActivity,
           let bytes = try? JSONEncoder().encode(activity) {
            cacheBytes += Int64(bytes.count)
        }
        if let previews,
           let bytes = try? JSONEncoder().encode(previews) {
            cacheBytes += Int64(bytes.count)
        }
        return TimelineSnapshot(sessionID: session.id, cursor: cursor,
                                hasOlderItems: hasOlderItems, hasNewerItems: hasNewerItems,
                                excludesAgentChildren: excludesAgentChildren ?? false,
                                pinned: session.pinned,
                                lastAccess: now.timeIntervalSince1970,
                                cacheBytes: cacheBytes, stateBlob: stateBlob, rows: rows,
                                deletedRowIDs: deletedRowIDs)
    }
}

/// One changed timeline row, carried from the main actor with the fields the
/// row store keys on already decoded, so the store never re-decodes it.
nonisolated struct V2SessionRowChange {
    let id: String
    let orderSeq: Int
    let updatedSeq: Int
    let raw: JSONValue
}

/// A row-diff save (see `V2SessionRepository`'s persistence checkpoints).
nonisolated struct V2SessionSave {
    /// The whole archive. Its state half is always written. Its `items` are
    /// written whole only when the store's row generation moved past
    /// `baseGeneration` (rows evicted or cleared since the caller's last
    /// save) or when the row store is unavailable (JSON fallback).
    var archive: V2SessionArchive
    let changedRows: [V2SessionRowChange]
    let deletedRowIDs: [String]
    /// The store generation the caller's persisted-row marks belong to; nil
    /// means it has none (a new or renamed entry), which forces a full write.
    let baseGeneration: Int?
    /// When the user last opened the session in this process (seconds
    /// since 1970), stored as the max with the saved value.
    var lastOpened: Double? = nil
}

/// What a row-diff save wrote. `generation` is the store's row generation
/// the caller's marks now belong to; `wroteAllRows` says the store wrote the
/// archive's whole window instead of just the changed rows.
nonisolated struct V2SessionSaveResult: Equatable {
    let generation: Int
    let wroteAllRows: Bool
}

/// An archive plus its timeline and SubAgent activity already decoded by the
/// store actor.
nonisolated struct V2SessionRestore {
    let archive: V2SessionArchive
    let items: [V2TimelineItem]
    let subAgentActivity: [String: [V2TimelineItem]]
    /// Whether the disk still holds rows older than `items`.
    let localHasOlderRows: Bool
    /// Raw payload bytes read for `items` (the opening byte budget).
    var payloadBytes: Int = 0
    /// The store's row generation at the read; nil when the rows did not
    /// come from (or were not imported into) the row store.
    var rowGeneration: Int? = nil
}

/// A page read from the local row store. `hasMore` means the store holds
/// another row on the same side of this page. `cursor` is the session cursor
/// captured by the last save; `hasNewerRows` is the saved window's own
/// `hasNewerItems` flag (rows known to be missing from the newest side).
nonisolated struct V2LocalTimelinePage {
    let items: [V2TimelineItem]
    let hasMore: Bool
    var cursor: String = ""
    var hasNewerRows = false
    /// The store's row generation at the read (see `V2SessionRestore`).
    var rowGeneration: Int? = nil

    init(items: [V2TimelineItem], hasMore: Bool, cursor: String = "", hasNewerRows: Bool = false,
         rowGeneration: Int? = nil) {
        self.items = items
        self.hasMore = hasMore
        self.cursor = cursor
        self.hasNewerRows = hasNewerRows
        self.rowGeneration = rowGeneration
    }
}

extension ChatAttachment {
    func archived() -> Self {
        // Uploaded bytes are retrievable by fileId. Keep the small thumbnail and
        // original local bytes only while an upload has not completed.
        var copy = Self(id: id, name: name, data: uploaded == nil ? data : Data(), mediaType: mediaType,
            previewData: previewData, pixelSize: pixelSize)
        copy.uploaded = uploaded
        return copy
    }
}
