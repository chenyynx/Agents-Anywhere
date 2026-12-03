import QuartzCore
import SwiftUI
import UIKit

/// L2 (§3.3): the SubAgent detail panel. Opened either from the capsule
/// (entry A) or from a timeline Agent card / SubAgent group (entry B).
///
/// pp 2026-10-08 flattened the panel: there are no per-turn pages any more —
/// a SubAgent shows while it runs and leaves once it ends (运行中显示，结束
/// 退场), with no duplicate names. pp 2026-11-15 gave entry A its reference
/// shape: a card list first, the chat-like detail behind a tap. The panel
/// therefore has two shapes:
///
/// - Entry A (opened from the capsule): a list of **every active card** in the
///   session (the same window ∪ sidecar union the capsule counts) — one card
///   per SubAgent, each with its live activity line. A card drops out of the
///   list on the next redraw once it reaches a terminal phase; tapping a card
///   pushes its detail. A detail the user is reading stays put even after its
///   card completes, so the final output is readable.
/// - Entry B (opened from a timeline card): the card's own detail directly,
///   with no list, so an ended dispatch stays browsable from history.
///
/// Everything renders from the presented rows, so the panel restores after a
/// relaunch and follows live updates exactly like the timeline does. A
/// main-only window (C2) carries no child rows at all, so its activity is read
/// on demand (C3) and merged with the live rows the window still receives.
struct SubAgentPanelSheet: View {
    let chat: SessionChatModel
    let deviceName: String?
    let fallbackRuntimeName: String?
    let onFile: (String) -> Void
    /// The second argument is the thumbnail already decoded by the bubble.
    let onAttachment: (V2AttachmentContent, UIImage?) -> Void
    /// Body-link routing for the child Code rows; see
    /// `CodeMessageRowView.onOpenLink`.
    let onOpenLink: (URL) -> Bool
    /// The card the panel was opened from, and how it was opened: a timeline
    /// card carries its own id (entry B), nil the whole panel (entry A, no
    /// anchor). The capsule still passes the newest active id, but entry A now
    /// always starts on the list (pp 2026-11-15), so the id is unused there.
    private let openingCardID: String?
    private let opensFromCapsule: Bool

    @Environment(\.dismiss) private var dismiss
    /// Entry A's navigation: the list is the root; a tapped card pushes its
    /// detail. Entry B starts on the detail and never pushes.
    @State private var path: [String] = []
    /// The live step-group map handed to the step sheet, so a running child
    /// group keeps appending steps while the sheet is open.
    @State private var liveStepGroups = TimelineLiveStepGroups()
    /// A tapped step group pushes the same detail sheet the chat timeline uses.
    @State private var stepGroupDetail: CodeStepGroupDetailRequest?
    /// Grouping memo (pp 2026-12-04): the body re-runs on every published
    /// flush of the session, so the card's units are rebuilt only when one of
    /// its rows actually changed. Not observed; it only caches.
    @State private var transcriptMemo = SubAgentTranscriptMemo()
    /// The probe window this page opened (subagent.frame).
    @State private var probeGeneration: Int?
    /// Silent pagination at the top of the detail (pp 2026-11-24): the manual
    /// 「加载更早的活动」 button is gone, matching Grok's windowed transcript.
    /// The cap and cooldown stop one long drag from chain-fetching a page per
    /// scroll event.
    @State private var autoLoadedOlderPages = 0
    @State private var lastAutoLoadAt = Date.distantPast
    private static let maxAutoLoadedOlderPages = 5
    private static let autoLoadCooldown: TimeInterval = 0.6
    /// The floating stop capsule matches the chat page's SubAgent capsule
    /// (41 pt tall, 15 pt side padding, 13 pt label); its tap target keeps 44.
    @ScaledMetric(relativeTo: .footnote) private var capsuleHeight: CGFloat = 41

    /// C3: the on-demand child-row source. It lives on the session model so
    /// its per-card cache outlives the sheet and feeds the local archive; this
    /// view only drives activation and cancellation.
    private var activity: SubAgentActivityStore { chat.session.subAgentActivity }

    init(chat: SessionChatModel, deviceName: String?, fallbackRuntimeName: String?,
         initialCardID: String?, opensFromCapsule: Bool = false,
         onFile: @escaping (String) -> Void = { _ in },
         onAttachment: @escaping (V2AttachmentContent, UIImage?) -> Void = { _, _ in },
         onOpenLink: @escaping (URL) -> Bool = { _ in false }) {
        self.chat = chat
        self.deviceName = deviceName
        self.fallbackRuntimeName = fallbackRuntimeName
        self.onFile = onFile
        self.onAttachment = onAttachment
        self.onOpenLink = onOpenLink
        self.openingCardID = initialCardID
        self.opensFromCapsule = opensFromCapsule
    }

    /// The window as of this flush, read once per `flushRevision` through the
    /// memo (pp 2026-12-04): the body then depends on `flushRevision` instead
    /// of every row's observable `value`, and repeated reads are free.
    private var windowRead: SubAgentTranscriptMemo.WindowRead { transcriptMemo.window(of: chat.timeline) }
    private var window: [V2TimelineItem] { windowRead.items }
    private var sidecar: [V2ActiveAgentCard] { chat.session.activeAgentCards }
    /// The panel's whole source: every top-level card the session holds, from
    /// the same union the capsule counts (pp 2026-10-08: 不分回合).
    private var sessionCards: [SubAgentCard] {
        transcriptMemo.sessionCards(of: chat.timeline, sidecar: sidecar)
    }
    /// The list's set — the active subset in dispatch order. Empty for entry
    /// B, which shows one card's detail with no list.
    private var activeCards: [SubAgentCard] {
        opensFromCapsule ? sessionCards.filter { $0.phase.isActive } : []
    }
    /// The card the sheet shows in detail: the pushed card (entry A), or the
    /// requested/newest card (entry B, which keeps an ended dispatch readable).
    /// Nil while entry A is showing the list.
    private var selectedCard: SubAgentCard? {
        if let id = path.last {
            return sessionCards.first(where: { $0.id == id })
        }
        guard !opensFromCapsule else { return nil }
        return SubAgentProgress.resolveSelection(sessionCards, requested: openingCardID)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if opensFromCapsule, !activeCards.isEmpty {
                    SubAgentAgentList(cards: activeCards, chat: chat) { path.append($0) }
                        .toolbar { SheetCloseToolbar { dismiss() } }
                } else if !opensFromCapsule, let card = selectedCard {
                    detail(card)
                } else {
                    SubAgentPanelEmptyState()
                        .navigationTitle("")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { SheetCloseToolbar { dismiss() } }
                }
            }
            .navigationDestination(for: String.self) { id in
                if let card = sessionCards.first(where: { $0.id == id }) {
                    detail(card)
                } else {
                    SubAgentPanelEmptyState()
                        .navigationTitle("")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { SheetCloseToolbar { dismiss() } }
                }
            }
        }
        .appSheetPresentation(.compact)
        .sheet(item: $stepGroupDetail) { request in
            CodeStepGroupDetailView(group: request.group,
                                    cwd: chat.session.metadata?.cwd,
                                    chat: chat,
                                    liveGroups: liveStepGroups,
                                    startsAtBottom: request.startsAtBottom)
        }
        // Every presentation starts a refresh window: rows restored from the
        // archive (or read by an earlier presentation) show immediately but
        // are fetched again online. Activation runs from both hooks so the
        // order SwiftUI picks between them cannot leave a stale first card.
        .onAppear {
            activity.beginPresentation()
            activateActivity()
        }
        .task(id: selectedCard?.id) { activateActivity() }
        // Live child rows reach the panel through the window; push them into
        // the store only when their identity/version set changes, so the merge
        // stays out of the body. The `updatedSeq` component is what lets a
        // status/content change (not just an id arriving) refresh the merged
        // copy that decides which rows the panel renders.
        .onChange(of: activityWindowRowSignature, initial: true) { _, _ in
            activity.updateWindow(childRows: liveActivityChildRows)
            republishLiveStepGroupsIfNeeded()
        }
        // A presented step sheet follows the group while it streams: every
        // published flush refreshes the map it reads.
        .onChange(of: chat.timeline.flushRevision) { _, _ in
            republishLiveStepGroupsIfNeeded()
        }
        .onDisappear { activity.cancel() }
    }

    /// Only a main-only window needs the on-demand read; a normal one already
    /// carries the child rows in `chat.timeline.rows`.
    private func activateActivity() {
        // A new card (or a new presentation) starts a fresh auto-load budget
        // and clears the cooldown, so its first reach-to-top can page at once.
        autoLoadedOlderPages = 0
        lastAutoLoadAt = .distantPast
        guard chat.session.windowExcludesAgentChildren, let card = selectedCard else { return }
        activity.activate(cardID: card.id,
            lineageIDs: SubAgentProgress.lineageIDs(of: card, in: window))
        // The lineage just changed; hand over this card's live rows at once.
        activity.updateWindow(childRows: liveActivityChildRows)
    }

    /// The silent 「load older」: when the reader reaches the top of the detail,
    /// ask the store for one more page. `activity.loadOlder` already guards the
    /// phase, `hasMore` and an in-flight request; the cap and cooldown here
    /// keep a single drag from fetching page after page.
    private func autoLoadOlderIfNeeded(_ card: SubAgentCard) {
        guard autoLoadedOlderPages < Self.maxAutoLoadedOlderPages,
              Date().timeIntervalSince(lastAutoLoadAt) >= Self.autoLoadCooldown,
              activity.phase == .loaded, activity.hasMore else { return }
        let rows = activityRows(of: card, in: activityItems)
        guard let oldest = rows.first?.value.orderSeq else { return }
        autoLoadedOlderPages += 1
        lastAutoLoadAt = Date()
        activity.loadOlder(beforeOrderSeq: oldest)
    }

    /// The identity set of the window rows belonging to the shown card. The
    /// ids — not the row contents — drive the merge: a streaming token updates
    /// the live row model in place, and the panel renders that model anyway.
    private var activityWindowRowSignature: Int {
        let lineage = activity.lineageIDs
        guard !lineage.isEmpty else { return 0 }
        // A hash, not a string per row (pp 2026-12-04): this runs on every
        // body pass, and the old `id#seq` strings allocated one per child row
        // each time. Count and order are part of the hash, as they were part
        // of the array.
        var hasher = Hasher()
        var count = 0
        for child in windowRead.children where lineage.contains(child.parent) {
            // A live row can change status/content under the same id; the
            // merged copy must follow so the activity filter never keeps a
            // row the timeline now hides.
            hasher.combine(child.item.id)
            hasher.combine(child.item.updatedSeq)
            count += 1
        }
        hasher.combine(count)
        return hasher.finalize()
    }

    private var liveActivityChildRows: [V2TimelineItem] {
        let lineage = activity.lineageIDs
        guard !lineage.isEmpty else { return [] }
        return windowRead.children.compactMap { lineage.contains($0.parent) ? $0.item : nil }
    }

    // MARK: Detail

    /// One card's detail: a miniature chat — the dispatch prompt as the user's
    /// bubble, then the same rows the timeline renders (assistant bubbles,
    /// tool cards, thinking), with the final-output fallback after. The status
    /// and stop affordances float over the body as glass pills (pp 2026-11-15),
    /// the same family as the timeline's 「到底部」 pill.
    private func detail(_ card: SubAgentCard) -> some View {
        // The transcript's horizontal inset comes from the chat column's own
        // metric (16 pt on phones, 20 pt once the container is wide), so the
        // prompt bubble lands exactly where the chat page's user bubble does
        // instead of 4 pt narrower on a 393 pt phone (pp 2026-11-16).
        GeometryReader { proxy in
            ScrollView {
                sections(card)
                    // Switching cards swaps the whole body in place, and the
                    // markdown block views are reused by block position while
                    // their reserved height only ever grows. Without an
                    // identity of its own the body keeps the previous card's
                    // heights, so a long block leaves a blank gap in a short
                    // one (pp, device, 2026-10-05).
                    .id(card.id)
                    .padding(.horizontal,
                             TimelineListMetrics.horizontalInset(containerWidth: proxy.size.width))
                    // Clear the floating stop capsule at the bottom.
                    .padding(.top, 8)
                    .padding(.bottom, 76)
            }
            .overlay(alignment: .bottom) {
                stopPills(card).padding(.bottom, 12)
            }
            // Reaching the transcript's top asks for one older page; the
            // helper owns the phase/hasMore guards and the page cap.
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= 32
            } action: { wasAtTop, isAtTop in
                guard isAtTop, !wasAtTop else { return }
                autoLoadOlderIfNeeded(card)
            }
        }
        // subagent.frame (pp 2026-12-04): the detail page's own frame trail.
        // `task(id:)` restarts the window when the shown card changes in place.
        .task(id: card.id) {
            probeGeneration = SubAgentPanelProbe.shared.begin(sessionID: chat.session.id, cardID: card.id)
        }
        .onDisappear { SubAgentPanelProbe.shared.end(cardID: card.id, generation: probeGeneration) }
        // The chat page's own page colour (#F9F9F7 / #151515); the list uses
        // the same value through the composer-sheet token.
        .background(Color(uiColor: CodePageTheme.pageBackgroundUIColor).ignoresSafeArea())
        // Just the task name — no device/runtime subtitle (pp 2026-11-16).
        .navigationTitle(card.taskName)
        .navigationBarTitleDisplayMode(.inline)
        // A pushed detail already carries the system Back button, so the
        // sheet's leading X would sit right beside it as a second exit that
        // does something else (pp 2026-11-16). Only the root detail — entry B,
        // which has no Back — keeps the X; the pushed one closes by Back or by
        // dragging the sheet down.
        .toolbar {
            if path.isEmpty { SheetCloseToolbar { dismiss() } }
        }
    }

    // MARK: Floating controls

    /// The stop affordance as a floating glass capsule at the bottom, sized
    /// like the chat page's SubAgent capsule (41 pt tall, 15 pt side padding,
    /// 13 pt label). 门控不渲染: nothing without the usable
    /// `session.subagent_control` capability and nothing for a card without
    /// live tasks.
    @ViewBuilder private func stopPills(_ card: SubAgentCard) -> some View {
        let tasks = SubAgentProgress.stopTasks(for: card, capabilities: chat.session.runtime.capabilities)
        if !tasks.isEmpty {
            HStack(spacing: 8) {
                ForEach(tasks) { task in
                    Button { Task { await chat.stopSubagent(taskID: task.taskID) } } label: {
                        Label(String(localized: "结束任务"), appSymbol: "stop.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 15)
                            .frame(height: capsuleHeight)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(chat.stoppingSubagentTaskIDs.contains(task.taskID))
                    .opacity(chat.stoppingSubagentTaskIDs.contains(task.taskID) ? 0.5 : 1)
                    .accessibilityIdentifier("chat.subagent.stop.\(task.taskID)")
                    .accessibilityLabel(stopAccessibilityLabel(task: task, multiple: tasks.count > 1))
                }
            }
        }
    }

    /// The control is the feature's own body; the task's name joins only when
    /// controls are stacked, so VoiceOver can tell the buttons apart.
    private func stopAccessibilityLabel(task: SubAgentTask, multiple: Bool) -> String {
        let base = String(localized: "结束任务")
        guard multiple, let label = task.label else { return base }
        return "\(base) \(label)"
    }

    // MARK: Body

    @ViewBuilder private func sections(_ card: SubAgentCard) -> some View {
        // C3 owns the (window ∪ fetched) union as store state; a normal window
        // still reads the timeline directly, exactly as before.
        let items = activityItems
        VStack(alignment: .leading, spacing: 20) {
            // §3.3 honesty: a card with no loaded row anywhere in its lineage —
            // its own row gone from the window (the sidecar still holds the
            // card) and no sibling's rows either — has its own name, phase and
            // prompt but none of its activity. Say so instead of rendering a
            // blank body that reads as "nothing happened". A resume-alias card
            // passes this gate through its sibling's rows (pp 2026-10-09).
            // A main-only window (C2) can never carry the child rows, so the
            // card's own row must not pass the gate there; C3's fetched rows
            // are the only thing that can.
            if showsContentNotLoaded(card, in: items) {
                notLoadedNotice
            }
            promptSection(card)
            // One resolution per pass, shared by the list and the 「最终输出」
            // duplicate check (both used to run their own scan).
            let rows = timedActivityRows(of: card, in: items)
            activitySection(card, rows: rows)
            outputSection(card, rows: rows)
        }
    }

    /// The rows the activity list reads. A main-only window uses the store's
    /// merged state (live child rows ∪ fetched pages); a normal window already
    /// carries everything in `chat.timeline.rows`.
    private var activityItems: [V2TimelineItem] {
        guard chat.session.windowExcludesAgentChildren else { return window }
        // Between a card switch and the store's activation the store still
        // holds the previous card's rows; never show one card's activity under
        // another card's header, even for a frame.
        guard activity.cardID == selectedCard?.id else { return [] }
        return activity.displayRows
    }

    /// Whether the panel must say 「内容未加载」. Today's rule (no row of the
    /// card's lineage in the window) stays for a normal window. A main-only
    /// window settles it only after its on-demand read: zero child rows then
    /// means the activity really is not loaded, while a read still in flight
    /// must not claim it.
    private func showsContentNotLoaded(_ card: SubAgentCard, in items: [V2TimelineItem]) -> Bool {
        // An active card with no rows is waiting for its first activity, not
        // missing its content: the working row speaks for it (pp 2026-11-24).
        if card.phase.isActive { return false }
        guard chat.session.windowExcludesAgentChildren else {
            return !SubAgentProgress.isContentLoaded(card, in: window)
        }
        switch activity.phase {
        case .loaded, .unsupported, .offline:
            return !SubAgentProgress.isContentLoaded(card, in: items, windowExcludesAgentChildren: true,
                lineage: activity.lineageIDs.isEmpty ? nil : activity.lineageIDs)
        case .idle, .loading, .loadingOlder, .failed:
            // Not known yet, or the failure row below already says why.
            return false
        }
    }

    /// Neutral copy: the rows are outside the loaded window, whatever the
    /// reason — no turn is named (pp 2026-10-08: 不分回合).
    private var notLoadedNotice: some View {
        Text(String(localized: "内容未加载"))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 14))
    }

    /// The dispatch prompt in the bubble the current chat page paints user
    /// messages with (`CodeUserBubble`, neutral and right-aligned), not the
    /// retired Chat page's accent bubble. The detail is a
    /// miniature chat: the instruction on the right, the subagent's own rows
    /// (assistant bubbles, tool cards, thinking) underneath.
    @ViewBuilder private func promptSection(_ card: SubAgentCard) -> some View {
        if let prompt = card.prompt, !prompt.isEmpty {
            CodeUserBubble(text: prompt)
        }
    }

    /// The card's activity as one chronological list, rendered through the
    /// current Chat page's grouping (pp 2026-11-16): step-group rows for runs
    /// of thinking/tool calls and chat body rows for text, instead of the
    /// retired per-row list. Prompt and final output stay at the ends. Which
    /// rows qualify is `SubAgentProgress.activityRows` — its lineage merge
    /// means a resume-alias card shows the original dispatch card's rows —
    /// through the same `isVisibleInChat` gate the chat applies, so hidden
    /// rows and empty reasoning never enter the panel.
    @ViewBuilder private func activitySection(_ card: SubAgentCard, rows: [ChatTimelineRowModel]) -> some View {
        // An empty, settled read renders nothing here (the not-loaded notice
        // already speaks for it); an empty VStack would still eat the outer
        // stack's spacing. An active card with nothing loaded yet shows the
        // chat's own working row instead — the panel mirrors the transcript,
        // where a live step group carries the mark and a standalone working
        // row speaks only while no live steps exist.
        if !rows.isEmpty || hasActivityStatus() || showsStandaloneWorkingRow(card: card, rows: rows) {
            VStack(alignment: .leading, spacing: 8) {
                // The on-demand read's own state (C3). Only a main-only window
                // ever leaves `.idle`: a normal window already holds the rows.
                switch activity.phase {
                case .loading:
                    loadingRow(String(localized: "正在加载子代理活动…"))
                case .failed(let message):
                    activityFailure(message)
                case .loadingOlder, .loaded, .idle, .unsupported, .offline:
                    EmptyView()
                }
                if !rows.isEmpty {
                    // pp 2026-10-30/11-16: the activity follows the current
                    // Chat page — `TimelineChatGrouping` step groups for runs
                    // of thinking/tool rows and the chat body rows for text —
                    // instead of the retired per-row list.
                    // Lazy: after a few pages this list can hold hundreds of
                    // rows.
                    chatTranscript(rows, card: card)
                } else if showsStandaloneWorkingRow(card: card, rows: rows) {
                    workingRow(card)
                }
            }
        }
    }

    /// The main transcript's working-row gate, re-expressed for the panel: the
    /// standalone row joins only while no live step group carries the mark
    /// (`SendFramePresentation.showsWorkingRow`). Here that means the card is
    /// active and the panel has no activity to group yet; a settled card keeps
    /// the not-loaded notice instead.
    private func showsStandaloneWorkingRow(card: SubAgentCard,
                                           rows: [ChatTimelineRowModel]) -> Bool {
        guard rows.isEmpty, card.phase.isActive else { return false }
        switch activity.phase {
        case .loading, .loadingOlder, .failed:
            // The store's own spinner/failure row already speaks for those.
            return false
        case .idle, .loaded, .unsupported, .offline:
            return true
        }
    }

    /// The chat profile's neutral working row (`正在处理中…` + the flipbook mark
    /// + the shared shimmer). The subagent has no standalone runtime state, so
    /// its own dispatch time seeds the phase.
    @ViewBuilder private func workingRow(_ card: SubAgentCard) -> some View {
        CodeWorkingStatusRow(isRunning: true,
                             markBody: .think,
                             phase: .working(startedAt: card.dispatchedAt ?? Date()),
                             usesChatWorkingStyle: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("chat.subagent.working")
    }

    /// The child transcript through the chat profile's own grouping: step
    /// groups for runs of reasoning/tool rows, message rows for body text, and
    /// the old row view only for a standalone fallback. `isLiveTail` matches
    /// the chat page's rule — only the active card's trailing step group keeps
    /// the dots.
    @ViewBuilder private func chatTranscript(_ rows: [ChatTimelineRowModel],
                                             card: SubAgentCard) -> some View {
        let profile = chat.session.metadata.map { CodeRuntimeProfile(meta: $0) } ?? .generic
        let units = transcriptUnits(rows, card: card, profile: profile, notesPass: true)
        let rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let lastStepGroupID: String? = {
            guard card.phase.isActive, let last = units.last else { return nil }
            if case let .stepGroup(group, _) = last { return group.id }
            return nil
        }()
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(units) { unit in
                switch unit {
                case let .stepGroup(group, _):
                    CodeStepGroupRowView(group: group,
                                         cwd: chat.session.metadata?.cwd,
                                         isLiveTail: group.id == lastStepGroupID,
                                         // The panel is not the main timeline:
                                         // keep its old live-pose behaviour.
                                         isMarkOwner: true) {
                        // Publish once before opening so the sheet never shows
                        // an older map than the tapped snapshot.
                        publishLiveStepGroups(card)
                        stepGroupDetail = CodeStepGroupDetailRequest(
                            group: group, startsAtBottom: group.id == lastStepGroupID)
                    }
                case let .message(key, rowIDs):
                    // The chat page's body rows are Code rows too; opt the
                    // builder into the child rows the main timeline hides.
                    let groupRows = rowIDs.compactMap { rowsByID[$0] }
                    if !groupRows.isEmpty {
                        CodeMessageRowView(
                            group: ChatTimelineGroup(kind: .single, rows: groupRows,
                                                     explicitID: key),
                            profile: profile,
                            includesSubAgentChildren: true,
                            cwd: chat.session.metadata?.cwd,
                            onAttachment: onAttachment,
                            onOpenLink: onOpenLink)
                    }
                case let .standalone(rowID):
                    if let row = rowsByID[rowID] {
                        // The same Code-side fallback the main transcript uses
                        // for a standalone row (compaction divider, marker,
                        // artifact); the retired Chat row no longer draws.
                        CodeStandaloneRowView(
                            group: ChatTimelineGroup(kind: .single, rows: [row],
                                                     explicitID: nil),
                            chat: chat,
                            profile: profile,
                            onAttachment: onAttachment,
                            onFile: onFile,
                            onOpenLink: onOpenLink)
                    }
                }
            }
            // No live step group carries the mark (a message tail or an empty
            // tail): the chat's standalone working row does, exactly like the
            // page (SendFramePresentation.showsWorkingRow).
            if card.phase.isActive, lastStepGroupID == nil {
                workingRow(card)
            }
        }
    }

    /// `activityRows` plus the probe's clock. The probe adds the memo's own
    /// window-rebuild time (read earlier in the pass, by the card lookup), so
    /// prepMs covers the window read, the row resolution and the grouping,
    /// not only the memoised part.
    private func timedActivityRows(of card: SubAgentCard, in items: [V2TimelineItem]) -> [ChatTimelineRowModel] {
        let started = CACurrentMediaTime()
        let rows = activityRows(of: card, in: items)
        SubAgentPanelProbe.shared.notePrep(ms: (CACurrentMediaTime() - started) * 1000,
                                           windowBuilds: transcriptMemo.windowBuilds,
                                           windowSeconds: transcriptMemo.windowBuildSeconds)
        return rows
    }

    /// The card's grouped units through the memo. A rebuild also runs the
    /// split diagnostic (subagent.units), which only a new shape can change.
    /// `notesPass` feeds the panel's frame probe from the body's own pass.
    private func transcriptUnits(_ rows: [ChatTimelineRowModel], card: SubAgentCard,
                                 profile: CodeRuntimeProfile,
                                 notesPass: Bool) -> [TimelineChatUnit] {
        let started = CACurrentMediaTime()
        let items = rows.map(\.value)
        let result = transcriptMemo.units(cardID: card.id, items: items, profile: profile) {
            TimelineChatGrouping.units(items: items,
                                       profile: profile,
                                       interactionTargets: [],
                                       excludesSubAgentChildren: false,
                                       splitsOnTurnChange: false)
        }
        if result.rebuilt {
            // diag 2026-12-04: name what split the step run (subagent.units).
            SubAgentGroupingSplit.noteIfSplit(units: result.units, items: items,
                                              cardID: card.id, sessionID: chat.session.id)
        }
        if notesPass {
            SubAgentPanelProbe.shared.notePass(ms: (CACurrentMediaTime() - started) * 1000,
                                               rebuilt: result.rebuilt,
                                               rows: rows.count,
                                               active: card.phase.isActive)
        }
        return result.units
    }

    /// The step sheet reads this map while it is open: a running child group
    /// settles and appends steps without closing/reopening the sheet. The
    /// snapshot passed at tap time remains the fallback once the group leaves
    /// the window.
    private func publishLiveStepGroups(_ card: SubAgentCard) {
        let profile = chat.session.metadata.map { CodeRuntimeProfile(meta: $0) } ?? .generic
        let rows = activityRows(of: card, in: activityItems)
        let units = transcriptUnits(rows, card: card, profile: profile, notesPass: false)
        var groups: [String: TimelineStepGroup] = [:]
        for case let .stepGroup(group, _) in units { groups[group.id] = group }
        liveStepGroups.publish(groups)
    }

    /// While the step sheet is open, every activity change republishes the
    /// grouped steps so a running group settles and appends in place instead
    /// of freezing at the tapped snapshot (review 2026-11-16).
    private func republishLiveStepGroupsIfNeeded() {
        guard stepGroupDetail != nil, let card = selectedCard else { return }
        publishLiveStepGroups(card)
    }

    private func hasActivityStatus() -> Bool {
        switch activity.phase {
        case .loading, .failed: return true
        case .loadingOlder, .loaded, .idle, .unsupported, .offline: return false
        }
    }

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().progressViewStyle(.circular).controlSize(.small)
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private func activityFailure(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message).font(.footnote).foregroundStyle(.secondary)
            Button(String(localized: "重试")) { activity.retry() }
                .font(.footnote.weight(.medium))
                .frame(minHeight: 32)
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
        }
    }

    @ViewBuilder private func outputSection(_ card: SubAgentCard, rows: [ChatTimelineRowModel]) -> some View {
        // `finalOutputSummary` returns nil exactly while the activity stream
        // above already renders this same reply, so a finished card shows its
        // final answer once, not twice (pp 2026-10-15 真机). When the reply is
        // not visible as a row (it sits outside the loaded window, a killed
        // notice carries none), the summary is the only copy and still renders.
        // `activityItems` (not `window`) is the body actually rendered above: a
        // main-only window carries no child rows, so reading `window` here
        // would miss the reply the on-demand read did load and render it twice.
        // `rows` is `SubAgentProgress.activityRows` over `activityItems` with
        // the same lineage, so this is `finalOutputSummary`'s own rule; the
        // memo only skips the text scan while the rows and summary hold.
        if !card.phase.isActive,
           let summary = transcriptMemo.finalOutputSummary(summary: card.summary,
                                                           cardID: card.id,
                                                           items: rows.map(\.value)) {
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel(String(localized: "最终输出"))
                ChatMarkdownView(text: summary)
            }
        }
    }

    /// The card's visible activity rows, as row models. Membership and order
    /// come from the ClientCore rule (`SubAgentProgress.activityRows`, which
    /// merges a resume alias with its original dispatch card). A row the live
    /// window holds keeps the chat's own model (and its reveal state); a row
    /// that came only from the on-demand read (C3) gets a model owned by the
    /// activity store, so it survives body re-evaluations.
    private func activityRows(of card: SubAgentCard, in items: [V2TimelineItem]) -> [ChatTimelineRowModel] {
        // A main-only read returns child rows only; the lineage must come from
        // the window's card rows, or a resume-alias card would filter its
        // dispatch sibling's rows away and render nothing.
        let visible = SubAgentProgress.activityRows(
            of: card, in: items,
            lineage: activity.lineageIDs.isEmpty ? nil : activity.lineageIDs)
        guard !visible.isEmpty else { return [] }
        // The window's id index is built once per flush by the memo.
        let models = windowRead.modelsByID
        return visible.map { models[$0.id] ?? activity.rowModel(for: $0) }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The flat panel's only empty state (pp 2026-10-08: 宁简勿怪): reached when
/// the session holds no top-level SubAgent card at all — no active work and
/// nothing to browse. A single quiet line, no chip and no turn wording.
private struct SubAgentPanelEmptyState: View {
    var body: some View {
        VStack {
            Spacer(minLength: 0)
            Text(String(localized: "暂无子代理"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: CodePageTheme.pageBackgroundUIColor).ignoresSafeArea())
    }
}
