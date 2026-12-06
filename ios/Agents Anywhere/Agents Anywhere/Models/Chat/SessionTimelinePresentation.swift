import Foundation
import Observation

/// Preferences shared by the model (ClientCore) and the app target. The key
/// lives here so the hidden-presentation gate and the Settings toggle cannot
/// drift apart.
nonisolated enum SessionTimelinePreferences {
    static let hiddenPauseKey = "aa.native.tabs.hidden-pause"
}

@MainActor @Observable
final class ChatTimelineRowModel: Identifiable {
    let id: V2TimelineItemID
    private(set) var value: V2TimelineItem
    /// The same item as `value`, outside Observation. The collection adapter
    /// re-plans on `flushRevision` (every `value` write bumps it in the same
    /// flush), so its whole-window passes need neither a per-row dependency
    /// nor the observable getter's struct copy: on a ~1,700-row window those
    /// two made `value.getter` the top frame of a tab switch (b1909).
    @ObservationIgnored private(set) var snapshot: V2TimelineItem {
        didSet {
            snapshotVersion &+= 1
            scanFactsCache = nil
        }
    }
    /// Moves exactly when `snapshot` is replaced. The adapter compares
    /// (row object, version) to find the frozen prefix of the window
    /// (`TimelineRowPrefixTracker`) without comparing wire items.
    @ObservationIgnored private(set) var snapshotVersion = 0
    @ObservationIgnored private var scanFactsCache: TimelineRowScanFacts?
    /// The window-scan probes of this row version, computed on first read.
    var scanFacts: TimelineRowScanFacts {
        if let scanFactsCache { return scanFactsCache }
        let facts = TimelineRowScanFacts(snapshot)
        scanFactsCache = facts
        return facts
    }
    private(set) var structure: TimelineRowStructure
    private(set) var text: String
    private(set) var isRevealing = false
    /// When true, the TextKit reveal engine owns visibility: `flush` publishes
    /// the full received text instead of withholding the last glyph and
    /// batching at the legacy 0.24 s cadence.
    private(set) var rendererOwnedReveal = false
    private(set) var layoutGeneration = 0
    @ObservationIgnored private(set) var settlesAt: TimeInterval = 0
    @ObservationIgnored private var hasFlushed = false
    @ObservationIgnored private var entryCache: (cwd: String?, entry: TimelineEntryPresentation)?
    /// False while a streaming batch withholds the final glyph of the received text.
    @ObservationIgnored private var displaysFullText = false
    /// Whether the last `flush(_:animate:now:)` could have changed anything a
    /// view reads. The presentation publishes (`flushRevision`) only when
    /// some row reports true, so restaging an unchanged window is free.
    @ObservationIgnored private(set) var lastFlushChanged = false

    init(_ value: V2TimelineItem, animate: Bool = false) {
        id = value.id; self.value = value; snapshot = value
        structure = TimelineRowStructure(value)
        text = animate ? "" : value.displayText
    }

    /// Returns true when newly displayed text starts a reveal batch.
    @discardableResult
    func flush(_ next: V2TimelineItem, animate: Bool, now: TimeInterval) -> Bool {
        // Unchanged rows neither recompute their structure nor rescan their text.
        if hasFlushed && snapshot == next && (animate || displaysFullText) {
            let wasRevealing = isRevealing
            settle(now: now)
            lastFlushChanged = wasRevealing != isRevealing
            return false
        }
        lastFlushChanged = true
        hasFlushed = true
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStreamFlush()
#endif

        // Renderer-owned reveal: the TextKit cursor decides what is visible.
        // Publish the whole received text and never enter the legacy reveal
        // batching/withholding path.
        if rendererOwnedReveal {
            let received = next.displayText
            let appending = received.hasPrefix(text)
            if !appending { layoutGeneration += 1 }
            if received != text { text = received }
            displaysFullText = true
            isRevealing = false
            if snapshot != next { value = next; snapshot = next; entryCache = nil }
            let nextStructure = TimelineRowStructure(next)
            if structure != nextStructure { structure = nextStructure }
            return false
        }

        let received = next.displayText
        let appending = received.hasPrefix(text)
        // Snapshots/corrections are authoritative replacements, not token deltas.
        if !appending { layoutGeneration += 1 }
        let safeText = animate && appending && next.isStreamingText && !received.isEmpty
            ? String(received.dropLast()) : received
        let displayed = safeText.hasPrefix(text) || !appending ? safeText : received
        displaysFullText = displayed == received
        var started = false
        if displayed != text {
            isRevealing = animate && appending
            started = isRevealing
            if isRevealing { settlesAt = now + ReplyPresentation.revealSeconds + ReplyPresentation.drawSlack }
            text = displayed
        }
        if snapshot != next { value = next; snapshot = next; entryCache = nil }
        let nextStructure = TimelineRowStructure(next)
        if structure != nextStructure { structure = nextStructure }
        if !animate || now >= settlesAt { isRevealing = false }
        return started
    }

    /// Switch this row to renderer-owned reveal. The caller enables it only
    /// when the TextKit reveal renderer owns the row; the legacy SwiftUI path
    /// keeps the default batched/withheld presentation.
    func useRendererOwnedReveal() {
        guard !rendererOwnedReveal else { return }
        rendererOwnedReveal = true
        isRevealing = false
        displaysFullText = true
        let latest = value.displayText
        if !latest.hasPrefix(text) { layoutGeneration += 1 }
        if latest != text { text = latest }
    }

    /// Tool/marker rows parse their payload once per item version instead of
    /// on every body evaluation of the row and its expanded details.
    func entry(cwd: String?) -> TimelineEntryPresentation {
        // Touch the stored item before the cache short-circuits. SwiftUI
        // registers an Observation dependency per body evaluation, so a view
        // re-running against the cached entry would otherwise drop its
        // dependency on `value`; a later status-only update (the compact
        // marker settling from running to done) then never re-evaluated the
        // view, and its title kept the progress words until the session was
        // reopened (pp 2026-11-15, b1230: 「正在压缩对话…」stayed after the
        // compaction finished).
        _ = value
        if let entryCache, entryCache.cwd == cwd { return entryCache.entry }
        let entry = TimelineEntryPresentation(item: value, cwd: cwd)
        entryCache = (cwd, entry)
        return entry
    }

    /// The drawing clock follows the last revealed batch, not the item's
    /// running status. A tool wait or thinking pause stops redrawing; the next
    /// appended text starts a new batch.
    func settle(now: TimeInterval) {
        if now >= settlesAt { isRevealing = false }
    }
}

/// Receives full repository projections without exposing each transport frame to
/// SwiftUI. Only flush() publishes rows. Received text waits in `pending` while
/// the previous batch reveals; the next batch goes on screen when it ends.
@MainActor @Observable
final class SessionTimelinePresentation {
    private(set) var rows: [ChatTimelineRowModel] = []
    private(set) var pendingMessages: [V2PendingMessage] = []
    private(set) var hasPresentedSnapshot = false
    /// Bumped whenever a presentation drops rows that were on screen — the
    /// opening's trim/latest-page surgery and any wholesale recovery or
    /// snapshot replacement. A pure append never bumps it. The timeline view
    /// re-asserts its opening return on every bump so a replaced window can
    /// never render from its own top: the scroll view anchors content-size
    /// changes to the top, so without the re-assert the reader is parked
    /// away from the newest rows until a manual scroll (2026-10-08).
    private(set) var windowRevision = 0
    /// Bumped once per published flush. Row text changes in place on a
    /// `ChatTimelineRowModel` (an observable class), so the `rows` array
    /// identity does not move when a streaming reply grows. The collection
    /// wrapper reads this value to re-evaluate and recompute content
    /// signatures; without it the new container would only notice a stream
    /// on the next unrelated model change.
    private(set) var flushRevision = 0
    @ObservationIgnored private var rowsByID: [V2TimelineItemID: ChatTimelineRowModel] = [:]
    @ObservationIgnored private var pending: [V2TimelineItem]?
    @ObservationIgnored private var animatePending = false
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var lastConnection: V2SessionConnectionState = .inactive
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    /// When the newest reveal batch ends and the buffer may publish again.
    @ObservationIgnored private(set) var nextBatchAt: TimeInterval = 0
    /// While a panel covers the transcript (the conversation outline) the
    /// presentation keeps ingesting every transport delta but publishes at
    /// most once a second. Even at the legacy 0.26 s batch, every publish
    /// re-planned the whole window (`TimelineChatContentAdapter` documents
    /// 20–30 ms per refresh on a 354-row window) and the panel still hitched
    /// 5–6 times a second while the agent was thinking (pp 2026-11-21, b1409).
    /// Closing flushes once, so the chat is current in that same turn.
    ///
    /// The same cadence covers a session whose tab pages are all hidden: the
    /// mounted page still observes every `rows`/`flushRevision` change, and
    /// its SwiftUI body (context estimate included) was enough to drop frames
    /// while the reader scrolled another tab (pp 2026-11-27). Data is still
    /// ingested on every delta; only publication is throttled, and the first
    /// visible page flushes once.
    @ObservationIgnored private var outlineCadence = false
    @ObservationIgnored private var hiddenCadence = false

    var backgroundCadence: Bool { outlineCadence || hiddenCadence }

    /// Covered publishes: one per second. The chat behind the panel still
    /// updates; it just does so in visible steps while it is covered.
    nonisolated static let backgroundInterval: TimeInterval = 1

    /// Turns the covered cadence on while the outline panel is up. The caller
    /// clears it and flushes once on close, so the transcript is current in
    /// that same turn instead of catching up over the following frames.
    func setBackgroundCadence(_ enabled: Bool) {
        outlineCadence = enabled
    }

    /// No page of this session is visible. Keep receiving every delta, publish
    /// at most once a second, and flush once when a page comes back.
    func setHiddenCadence(_ hidden: Bool) {
        guard hiddenCadence != hidden else { return }
        hiddenCadence = hidden
        if !hidden { flush() }
    }

    func presentOpening(_ items: [V2TimelineItem], pendingMessages: [V2PendingMessage]) {
        stage(items, animate: false)
        flush()
        synchronizePending(pendingMessages)
    }

    func receive(_ observation: V2SessionObservation) {
        defer { lastConnection = observation.connection }
        guard let data = observation.data else { return }
        stage(data.items, animate: initialized && lastConnection == .connected && observation.connection == .connected)
        initialized = true
    }

    func stage(_ items: [V2TimelineItem], animate: Bool) {
        pending = items.filter(\.isVisibleInChat)
        // Once a recovery snapshot is staged, preserve its snap semantics until
        // that tick even if a live event arrives immediately afterwards.
        animatePending = pendingWasStaged ? animatePending && animate : animate
        pendingWasStaged = true
        wake?.yield(())
    }
    @ObservationIgnored private var pendingWasStaged = false

    func flush(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let signpost = PerfSignpost.begin("timeline.flush")
        defer { PerfSignpost.end("timeline.flush", signpost) }
        // Release-build split of the flush (b2035 attributed ~420 ms of a cold
        // open to work outside the adapter): one line when a flush costs
        // 6 ms or more, with the window size and whether it published.
        let costStart = ProcessInfo.processInfo.systemUptime
        let costRevision = flushRevision
        let costRows = pending?.count ?? rows.count
        defer {
            let elapsed = (ProcessInfo.processInfo.systemUptime - costStart) * 1000
            if elapsed >= 6, ClientDiagnosticsLog.shared.isEnabled {
                ClientDiagnosticsLog.shared.record(
                    kind: "timeline.flush.cost",
                    detail: ["ms": String(format: "%.1f", elapsed),
                             "rows": String(costRows),
                             "published": flushRevision != costRevision ? "1" : "0"],
                    dedupe: false)
            }
        }
        if let pending {
            let previousTail = rows.last?.snapshot.orderSeq ?? Int.min
            var started = false
            // b1913: the repository re-emits the whole window on unrelated
            // session changes (connection, runtime, metadata), and a hidden
            // page flushes once when it comes back. Publishing those no-op
            // flushes re-planned the ~1,700-row window on every tab return
            // and drawer close while the session sat idle.
            var changed = !hasPresentedSnapshot
            var updated: [ChatTimelineRowModel] = []
            updated.reserveCapacity(pending.count)
            var orderChanged = pending.count != rows.count
            for (index, value) in pending.enumerated() {
                let existing = rowsByID[value.id]
                let animate = animatePending && (existing != nil || value.orderSeq > previousTail)
                let row: ChatTimelineRowModel
                if let existing { row = existing } else {
                    row = ChatTimelineRowModel(value, animate: animate && value.isAssistantText)
                    rowsByID[value.id] = row
                }
                if row.flush(value, animate: animate, now: now) { started = true }
                if row.lastFlushChanged { changed = true }
                if !orderChanged, rows[index] !== row { orderChanged = true }
                updated.append(row)
            }
            if started || backgroundCadence {
                nextBatchAt = now + (backgroundCadence
                    ? Self.backgroundInterval
                    : ReplyPresentation.batchInterval)
            }
            if orderChanged {
                // A drop of a previously presented row means the window itself
                // moved (a trim, a latest-page swap, a recovery replacement) —
                // the one shape that needs the viewport re-asserted. The
                // opening's own first presentation drops nothing and keeps the
                // claim with `open()`, and an append keeps every old id, so
                // neither bumps. An unchanged order drops nothing, so the two
                // id sets are only built when the order moved.
                let presented = Set(rows.map(\.id))
                rows = updated
                rowsByID = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
                if !presented.isSubset(of: Set(updated.map(\.id))) { windowRevision &+= 1 }
                changed = true
            }
            if !hasPresentedSnapshot { hasPresentedSnapshot = true }
            if changed { flushRevision &+= 1 }
            self.pending = nil; pendingWasStaged = false
        }
        // A reveal settling flips which renderer may own the row (the live
        // tail vs. the static TextKit body) without a wire revision change.
        // Publish one update so the collection re-evaluates that row; without
        // it the row can stay on the hosting path until an unrelated update.
        var revealSettled = false
        for row in rows where row.isRevealing {
            row.settle(now: now)
            if !row.isRevealing { revealSettled = true }
        }
        if revealSettled { flushRevision &+= 1 }
    }

    func run(sessionID: V2SessionID, repository: V2SessionRepository) async {
        let session = repository.session(id: sessionID)
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = signal.continuation
        defer { signal.continuation.finish(); wake = nil }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                defer { signal.continuation.finish() }
                for await value in repository.observe(sessionId: sessionID) {
                    guard !Task.isCancelled, let self else { return }
                    self.receive(value)
                }
            }
            group.addTask { @MainActor [weak self] in
                for await _ in signal.stream {
                    guard !Task.isCancelled, let self else { return }
                    repeat {
                        // Text received during a reveal waits for it to end, then
                        // goes on screen as one batch. Text after a pause shows at
                        // once. Without new text, poll briefly to notice arrivals
                        // and settle rows whose reveal has ended.
                        let now = ProcessInfo.processInfo.systemUptime
                        // Without new text, sleep until the earliest reveal ends
                        // instead of waking at a fixed cadence.
                        let wait = self.pending != nil ? self.nextBatchAt - now
                            : max(Self.minimumIdleWait, (self.rows.filter(\.isRevealing).map(\.settlesAt).min() ?? now) - now)
                        if wait > 0 {
                            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                        }
                        let current = ProcessInfo.processInfo.systemUptime
                        guard self.pending == nil || current >= self.nextBatchAt else { continue }
                        self.flush(now: current)
                        self.synchronizePending(session.pendingMessages)
                    } while !Task.isCancelled && (self.pending != nil || self.rows.contains { $0.isRevealing })
                }
            }
            await group.waitForAll()
        }
    }

    private static let minimumIdleWait: TimeInterval = 1.0 / 60

    func synchronizePending(_ messages: [V2PendingMessage]) {
        // Change optimistic membership in the same tick that publishes echoes,
        // avoiding a blank first user row between HTTP/realtime and UI clocks.
        //
        // A confirmed record outlives its session-model entry until the echo row
        // is actually presented. The model drops it as soon as the echo reaches
        // the projection, while this presentation only learns the row on the
        // next flush; a sync tick inside that gap used to publish an empty
        // pending list first. The layout then saw the user row's height vanish
        // for one refresh — the bottom anchor dipped ~70 pt and sprang back when
        // the echo landed (device 2026-10-31 08:26: p:… removed at 24.95, g:…
        // added at 24.97). Holding the confirmed record until `rows` carries the
        // echo makes the removal and the row one published state, so the height
        // table never loses the row.
        func isEchoed(_ message: V2PendingMessage) -> Bool {
            rows.contains {
                $0.value.role == .user && $0.value.source["clientMessageId"]?.stringValue == message.id
            }
        }
        var visible: [V2PendingMessage] = []
        visible.reserveCapacity(messages.count)
        for previous in pendingMessages {
            if let current = messages.first(where: { $0.id == previous.id }) {
                if !isEchoed(current) { visible.append(current) }
            } else if previous.delivery == .confirmed, !isEchoed(previous) {
                visible.append(previous)
            }
        }
        let kept = Set(visible.map(\.id))
        for message in messages where !kept.contains(message.id) && !isEchoed(message) {
            visible.append(message)
        }
        if pendingMessages.map(\.id) != visible.map(\.id) { pendingMessages = visible }
    }
}

extension V2TimelineItem {
    var isAssistantText: Bool {
        isReasoning || type == .message && role == .assistant
    }
    var isStreamingText: Bool {
        (status == .pending || status == .running)
            && isAssistantText
    }
}
