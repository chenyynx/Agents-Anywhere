import Foundation
import Observation
import QuartzCore

@MainActor @Observable
final class SessionChatModel {
    let session: V2SessionModel
    let timeline = SessionTimelinePresentation()
    /// The send's fly-in (official `SendFlight`): owned by the model so the
    /// composer, the timeline row and the page overlay share one lifetime.
    let sendFlight = SendFlightController()
    /// Captured by the composer before it clears the editor; consumed by
    /// `send(_:)` when the pending record exists.
    var pendingFlightSourceRect: CGRect?
    /// Re-reads the same rect while the keyboard dismisses (the B styles).
    var pendingFlightSourceProvider: (() -> CGRect?)?
    /// The same opening window `V2SessionCachePolicy` reads from disk.
    private static let openingWindow = V2SessionCachePolicy.defaultOpeningWindow
    let settings = ConversationSettings()
    /// On-demand reads of deferred summary rows. The repository owns the
    /// projection change; this store owns only the per-row phase the UI
    /// renders (idle / loading / failed / offline) and its in-flight dedupe.
    let deferredItems: DeferredItemStore
    var takeoverError: String?
    private(set) var takeoverUncertain = false
    /// True while Code rows are still revealing text (a replay draining after
    /// a tab return). The completion cue waits for this to clear so the buzz
    /// cannot land before the last replayed characters.
    private(set) var revealPending = false
    private(set) var isWorking: Bool {
        get { session.isPerformingAction }
        set { session.isPerformingAction = newValue }
    }
    /// Task ids whose SubAgent stop is accepted-and-unconverged (§A3). The
    /// matching control shows its in-flight disabled form until the card's
    /// terminal event removes the task, or the bounded release below fires.
    private(set) var stoppingSubagentTaskIDs: Set<String> = []
    /// Bound on the in-flight form: a terminal frame that never lands must
    /// not pin the control for good — the "超时清理" half of the contract.
    /// Long enough that a real stop's terminal event beats it by orders of
    /// magnitude, short enough not to read as a dead button.
    static let subagentStopDeadline: Duration = .seconds(20)
    @ObservationIgnored private let subagentStopReleaseDelay: Duration
    @ObservationIgnored private var subagentStopReleases: [String: Task<Void, Never>] = [:]
    /// The chat page reads `orbActivity` on every body evaluation, and the
    /// drawer's motion re-runs that body continuously. Recomputing the
    /// signals walks every timeline row and active card each time; cache
    /// them against the inputs they are derived from.
    @ObservationIgnored var orbSignalsCache: (key: Int, value: OrbActivitySignals)?
    private(set) var isLoadingSettings = false
    var error: String?
    /// Bumped on every refused send, so the toast can re-open even when the
    /// copy is byte-identical to one the user dismissed. A value change alone
    /// cannot signal that: the store dedups identical failures by design.
    private(set) var blockedSendTick = 0
    var settingsError: String?
    private(set) var isOpeningPrepared = false
    /// The transcript's opening bottom position is armed once per open.
    /// Re-entering the tab must keep the reader's position instead of
    /// snapping back to the bottom; a renderer switch is handled by
    /// `takeOpeningRenderModeChange`.
    @ObservationIgnored private(set) var hasArmedOpeningPosition = false
    /// The renderer that made the last opening placement. A switch rebuilds
    /// the bridge into a different item space, which cannot restore the old
    /// anchor.
    @ObservationIgnored private var placedOpeningRenderMode: String?
    /// The opening refresh (`repository.open`) finished, successfully or not.
    /// A cached window can be ready for display before that read returns; the
    /// viewport's automatic latest load must wait for it or the two reads race.
    private(set) var openingRefreshCompleted = false
    var isOpeningReady: Bool { isOpeningPrepared && timeline.hasPresentedSnapshot }
    /// The first opening return landed (or its bounded fallback expired). The
    /// cold-load mask waits for it so the reader never sees the top of the
    /// window before the opening positioning lands (D4).
    private(set) var openingPositionSettled = false
    /// A memory-cached visit reveals its snapshot and never shows the
    /// full-screen opening mask; the mask is reserved for true cold loads (D3).
    let opensFromCachedSnapshot: Bool
    /// Full-screen opening mask visibility. A cached visit never shows it; a
    /// cold load keeps it until the page is ready and the first return settled.
    var showsOpeningMask: Bool {
        guard !opensFromCachedSnapshot else { return false }
        return !isOpeningReady || !openingPositionSettled
    }
    private(set) var openingError: String?
    private(set) var responseRevision = 0
    private(set) var commands: [V2RuntimeCommand] = []
    private(set) var isLoadingCommands = false
    private(set) var commandsError: String?
    private(set) var isRunningCommand = false
    /// Success is transient; failures stay until the user dismisses them.
    var commandSuccess: CommandFeedback?
    var commandFailure: CommandFeedback?
    /// The short confirmation a model switch leaves behind — the AA form of
    /// the CLI's own "model set" note. Transient, and it never mentions the
    /// interrupt that accompanies the switch.
    var switchFeedback: CommandFeedback?
    /// Selector commands (model, permission, …) open the existing options sheet.
    private(set) var optionsRequest = 0
    @ObservationIgnored var onEditCreation: ((V2PendingMessage) -> Void)?
    @ObservationIgnored var onDiscardCreation: (() -> Void)?
    @ObservationIgnored let repository: V2SessionRepository
    /// Owns the live observer across tab switches: the view's `.task` is
    /// cancelled when the tab is hidden, but the repository closes the session
    /// socket when its last observer leaves.
    @ObservationIgnored private let liveRun = SessionLiveRun()
    /// The opening read (network latest page) and queue repair run once per
    /// page model. Re-appearing from another tab only re-attaches the UI.
    @ObservationIgnored private(set) var hasCompletedOpening = false
    /// Where each page's reader was when its tab left the screen. The same
    /// session can be open in both tabs, and each page restores its own
    /// point instead of the other page's.
    @ObservationIgnored private var scrollAnchors: [ChatPaneRole: ChatScrollAnchor] = [:]

    func scrollAnchor(for pane: ChatPaneRole) -> ChatScrollAnchor? {
        scrollAnchors[pane]
    }

    func setScrollAnchor(_ anchor: ChatScrollAnchor?, for pane: ChatPaneRole) {
        scrollAnchors[pane] = anchor
    }

    /// The reveal cursors live in the timeline adapter; it reports whether any
    /// row is still draining so the completion cue can wait for the last
    /// replayed characters instead of buzzing mid-replay (b1731 log: pump
    /// backlog 297, cue 1.2 s later).
    func setRevealPending(_ pending: Bool) {
        guard revealPending != pending else { return }
        revealPending = pending
    }
    @ObservationIgnored private let attachments: V2AttachmentService
    @ObservationIgnored private let files: V2WorkspaceFilesService?
    /// The next session's default, updated when this session's options sheet
    /// lands a model/effort change. See `RuntimeSelectionMemoryStore`.
    @ObservationIgnored private let selectionMemory: RuntimeSelectionMemoryStore

    init(session: V2SessionModel, repository: V2SessionRepository, attachments: V2AttachmentService, files: V2WorkspaceFilesService? = nil,
         subagentStopReleaseDelay: Duration = SessionChatModel.subagentStopDeadline,
         selectionMemoryDefaults: UserDefaults = .standard) {
        self.session = session; self.repository = repository; self.attachments = attachments
        self.files = files
        self.selectionMemory = RuntimeSelectionMemoryStore(scope: repository.scope,
                                                           defaults: selectionMemoryDefaults)
        self.subagentStopReleaseDelay = subagentStopReleaseDelay
        let sessionID = session.id
        deferredItems = DeferredItemStore { [weak repository] itemID in
            guard let repository else { throw CancellationError() }
            try await repository.loadDeferredItem(sessionId: sessionID, itemId: itemID)
        }
        // An empty restored window is not a cached snapshot: the row store
        // keeps session metadata after evicting rows, and treating that shell
        // as cached suppressed the cold mask while the newest page was still
        // downloading — the session looked broken (device 2026-11-01).
        // An unconfirmed outgoing bubble is local content that must show
        // immediately. A local creation carries it on its placeholder, and
        // the server entry a creation binds onto starts empty with the same
        // bubble staged. Without this the bound page cold-opened — blank
        // until the newest page returned — and replayed the send's entrance
        // (pp 2026-11-15: the bubble and the working row animated twice).
        opensFromCachedSnapshot = session.isLocalCreation
            || !session.pendingMessages.isEmpty
            || repository.cached(sessionId: session.id)?.items.isEmpty == false
        // Cached history can still be expensive to project. prepareOpening()
        // performs that work after the page's navigation transition settles.
        holdsSettledHeader = ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: ChatHeaderImmediateSessionState.enabled,
            opensFromCachedSnapshot: opensFromCachedSnapshot,
            isLocalCreation: session.isLocalCreation,
            hasLastKnownRuntimeState: session.runtime.state != nil)
        if holdsSettledHeader {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(ChatHeaderImmediateSessionState.openingGrace))
                self?.holdsSettledHeader = false
            }
        }
        // PendingSendStack: the reconnect trigger lives with the model (it is
        // kept by the pane store beyond the page), not with the stack view, so
        // offline-queued uploads finish even when the page is not on screen.
        session.onSendPathRestored = { [weak self] in
            Task { @MainActor [weak self] in await self?.resumeSendQueueAfterReconnect() }
        }
    }

    /// b1926: a reopened session the client already knows (cached window and
    /// a last-known runtime state) keeps its settled header for a short grace
    /// while the live link reconnects, instead of flashing the not-ready glow
    /// sweep for the 0.3–1 s the reconnect takes. Offline states still win;
    /// a link that is still not fresh after the grace shows the glow.
    /// See `ChatHeaderImmediateSessionState`.
    private(set) var holdsSettledHeader = false

    /// The authoritative answer: a turn is in flight according to live facts.
    /// Everything except the composer gates (timeline actions, subtitles,
    /// feedback) reads this value, so an optimistic turn end can never leak
    /// into anything but the send/stop decision.
    var isRunning: Bool {
        session.runtime.state?.status.isTurnInFlight == true
    }
    /// The transcript's view of the turn window: the runtime reports a turn
    /// in flight and no accepted stop is being predicted. Everything that
    /// paints "the agent is working" reads this instead of `isRunning`, so a
    /// stop tap settles the UI on the ack rather than waiting for the frames
    /// that report the idle turn (pp 2026-11-14).
    var isTurnStreaming: Bool {
        isRunning && !session.runtime.isPredictedIdle
    }
    /// What the transcript may paint as working. Adds the stop tap's own
    /// window to `isTurnStreaming`: from the tap until the ack, the turn is
    /// still in flight on the wire, but the user has already decided it ended
    /// — the step row must not keep spinning through that round trip
    /// (device 2026-11-14). The composer keeps reading `isTurnStreaming`, so
    /// the send key still waits for the ack.
    var isTranscriptStreaming: Bool {
        isTurnStreaming && !session.runtime.stopRequested
    }
    /// A step still reporting `running` after the user stopped the turn did
    /// not finish: draw its failure mark with the interrupted notice instead
    /// of waiting for the connector's terminal row (device 2026-11-14: the
    /// ⚠️ trailed the card by seconds). Keyed on the accepted stop, so the
    /// mark appears the moment the notice does; the server's own status
    /// replaces it as soon as it lands.
    var treatsRunningStepsAsFailed: Bool {
        session.runtime.predictedIdle || session.runtime.stopRequested
    }
    /// The composer's view of the same window: inside an accepted interrupt's
    /// optimistic window the send key is already usable.
    var isComposerStreaming: Bool { isTurnStreaming }

    /// The turns this client saw the user stop, anchored to their last
    /// main-agent rows. Stored on the session so the archive restores them
    /// across relaunches (pp 2026-11-14).
    var interruptedTurns: [V2InterruptedTurnMarker] { session.interruptedTurns }

    /// Cold-open recovery from the runtime state's interrupt source.
    func noteAuthoritativeInterruptIfNeeded() {
        session.noteAuthoritativeInterruptIfNeeded()
    }
    /// The configured instance name, like Web, then its runtime type. Status
    /// copy names the Agent the user chose instead of a generic "Agent".
    var agentName: String {
        let meta = session.metadata
        for name in [meta?.runtimeName, meta?.runtimeTypeDisplayName] {
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        return String(localized: "Agent")
    }
    var isDsh: Bool {
        guard let meta = session.metadata else { return false }
        return (meta.runtimeType ?? meta.runtime) == "dsh"
    }
    /// A send is staged/submitted or the runtime is between turns, so the
    /// transcript's own working row owns this gap. The sentence that used to
    /// explain it ("等待 X 回应…") belonged to the retired Chat page; the Code
    /// page draws `CodeWorkingStatusRow` instead (pp 2026-11-17).
    var isAwaitingReply: Bool {
        // A held steer waits for the next turn's boundary, not for this
        // turn's reply: it must not keep the working row on screen after a
        // stop. While the turn runs, `runtime.state.status` already covers it.
        let submitting = session.pendingMessages.contains {
            ($0.delivery == .sending || $0.delivery == .accepted) && !$0.isSteer
        }
        if submitting || session.awaitingReplyID != nil { return true }
        // Returning from the background drops the socket and with it the
        // freshness gate; the working row vanished and came back a moment
        // later with the reconnect (pp 2026-12-02). Keep the status the reader
        // left on screen while a reconnect is under way; offline or a failed
        // connection still clears it, and fresh facts settle it either way.
        let keepsLastKnown: Bool = {
            switch session.connection {
            case .offline, .failed: return false
            default: return session.runtime.wasFreshRecently
            }
        }()
        guard session.runtime.isFresh || keepsLastKnown,
              let status = session.runtime.state?.status else { return false }
        switch status {
        case .waiting, .pending, .running: return true
        default: return false
        }
    }
    /// Why the interaction surfaces cannot take a response right now.
    /// `.confirming` is the transient state right after returning from the
    /// background (live facts still refreshing); the question card ignores it
    /// — a line there read as noise, the card recovers by itself
    /// (pp 2026-11-20).
    enum ResponseBlock: Equatable {
        case sessionClosed, network, deviceOffline, invalidResponse, authentication, confirming
    }
    var responseBlock: ResponseBlock? {
        if !session.isValid { return .sessionClosed }
        if session.network.availability == .offline || session.connection == .offline { return .network }
        if session.metadata?.connectorStatus == .offline { return .deviceOffline }
        if session.runtime.isFresh { return nil }
        if session.failure?.kind == .invalidResponse { return .invalidResponse }
        if session.failure?.kind == .authentication { return .authentication }
        return .confirming
    }
    var responseUnavailableReason: String? {
        switch responseBlock {
        case nil: return nil
        case .sessionClosed: return String(localized: "会话已关闭。")
        case .network: return String(localized: "网络已断开，已填写的内容会保留。")
        case .deviceOffline: return String(localized: "设备已离线，已填写的内容会保留。")
        case .invalidResponse: return String(localized: "会话数据暂时无法解析，请刷新状态后回应。已填写的内容会保留。")
        case .authentication: return String(localized: "登录状态需要重新验证，已填写的内容会保留。")
        case .confirming: return String(localized: "正在确认 Agent 的最新状态，已填写的内容会保留。")
        }
    }
    /// The question card's gate: real blockers keep their line, the transient
    /// `.confirming` refresh does not.
    var responseBlockingReason: String? {
        guard let block = responseBlock, block != .confirming else { return nil }
        return responseUnavailableReason
    }
    var canAttach: Bool { session.runtime.allows("runtime.attachment") }
    /// Delivery shape for the long-paste decision. Unlike `canAttach` this
    /// keeps `unknown` while facts are stale, so a paste made at launch or
    /// offline still becomes a file card instead of reaching TextKit.
    var attachmentDelivery: AttachmentDelivery { session.runtime.attachmentDelivery }
    var canChangeTakeover: Bool {
        session.isValid && session.connection == .connected && session.metadata?.connectorStatus == .online
            && session.network.availability != .offline && !isWorking && !takeoverUncertain
    }
    var canBrowseFiles: Bool {
        session.isValid && session.metadata?.connectorStatus == .online && session.network.availability != .offline
            && session.metadata?.cwd?.isEmpty == false
    }

    // MARK: Commands

    private var connectorOnline: Bool {
        session.metadata?.connectorStatus == .online && session.network.availability != .offline
    }
    /// The runtime advertises commands at all, even when they cannot run now.
    var offersCommands: Bool { session.isValid && session.runtime.capabilities?.capability(id: "session.commands") != nil }
    var canUseCommands: Bool { session.runtime.allows("session.commands") && connectorOnline }
    var commandsUnavailableReason: String? {
        guard let capability = session.runtime.capabilities?.capability(id: "session.commands"), !canUseCommands else { return nil }
        if !connectorOnline { return String(localized: "设备离线") }
        if !capability.supported { return String(localized: "当前 Runtime 版本还不支持指令，升级后可用") }
        if let reason = capability.unavailableReason, !reason.isEmpty { return reason }
        return String(localized: "此会话暂时无法使用指令")
    }

    func loadCommands(force: Bool = false) async {
        guard canUseCommands, !isLoadingCommands else { return }
        isLoadingCommands = true
        commandsError = nil
        defer { isLoadingCommands = false }
        do {
            let loaded = try await repository.commands(sessionId: session.id, force: force)
            guard session.isValid else { return }
            commands = loaded
        } catch {
            if session.isValid, !Task.isCancelled { commandsError = error.localizedDescription }
        }
    }

    func commandBlock(_ command: V2RuntimeCommand) -> RuntimeCommandBlock? {
        if isRunningCommand || isWorking { return .busy }
        return command.block(status: session.runtime.state?.status, capability: canUseCommands,
            writable: session.metadata?.takeover == true, online: connectorOnline)
    }

    func commandBlockMessage(_ command: V2RuntimeCommand, _ block: RuntimeCommandBlock) -> String {
        switch block {
        case .busy: return String(localized: "Agent 忙碌中，暂时不能执行")
        case .readOnly: return String(localized: "开启接管后才能执行指令")
        case .offline: return String(localized: "设备离线")
        case .unavailable: return String(localized: "此会话暂时无法使用指令")
        case .disabled:
            switch command.disabledReason {
            case "session_unloaded": return String(localized: "请先打开此会话，再运行指令。")
            case "native_commands_unavailable": return String(localized: "此 Codex 版本尚不支持所需的指令操作。")
            case "codex_unavailable": return String(localized: "Codex 当前不可用。")
            case let reason?: return reason
            case nil: return String(localized: "此会话暂时无法使用指令")
            }
        }
    }

    /// Catalog commands matching the draft's slash token, or nil when the draft
    /// is not a command-like slash (e.g. a path or prose).
    func commandSuggestions(for text: String) -> [V2RuntimeCommand]? {
        guard let intent = SlashIntent(text), intent.isCommandLike, intent.suffix.isEmpty, !intent.multiline else { return nil }
        return commands.filter { $0.matches(intent.command) }
    }

    /// Only drafts naming a catalog command run as commands; the catalog is read
    /// first when needed so an intended command is never sent to the model.
    private func catalogCommand(for text: String) async -> V2RuntimeCommand? {
        guard let intent = SlashIntent(text), !intent.command.isEmpty, intent.isCommandLike, canUseCommands else { return nil }
        if commands.isEmpty { await loadCommands() }
        return commands.exact(intent)
    }

    /// The composer changed from its own native editor (capsule token
    /// insertion). Persist the draft like any other editor edit.
    func noteComposerChanged() {
        repository.draftDidChange(sessionID: session.id)
    }

    /// Autocomplete insert fallback when the native editor is not mounted:
    /// write `/name` back as plain text and keep focus.
    @discardableResult
    func complete(_ command: V2RuntimeCommand) -> String {
        let draft = session.composer
        let text = "/\(command.id)"
        draft.text = text
        draft.isFocused = true
        repository.draftDidChange(sessionID: session.id)
        return text
    }

    /// Menu choice: commands with arguments are completed into the draft.
    func choose(_ command: V2RuntimeCommand) async {
        if let block = commandBlock(command) { fail(commandBlockMessage(command, block)); return }
        let draft = session.composer
        let current = SlashIntent(draft.text).flatMap { [command].exact($0) } != nil ? draft.text : "/\(command.id)"
        // Prose typed before opening the ⌘ menu is kept; a partial "/comp" is replaced.
        let prose = SlashIntent(draft.text) == nil ? draft.text : ""
        if command.takesArguments {
            draft.text = current == "/\(command.id)" ? current + " " + prose : current
            draft.isFocused = true
            repository.draftDidChange(sessionID: session.id)
            return
        }
        await runCommand(command, raw: current, clearing: prose.isEmpty ? draft.text : nil)
    }

    /// `source` is the draft to clear on success (defaults to `raw`).
    func runCommand(_ command: V2RuntimeCommand, raw: String, clearing source: String? = nil) async {
        guard !isRunningCommand, session.isValid else { return }
        if let block = commandBlock(command) { fail(commandBlockMessage(command, block)); return }
        guard session.composer.attachments.isEmpty else { fail(String(localized: "运行指令前请移除附件；草稿会保留。")); return }
        guard let intent = SlashIntent(raw), let request = command.request(for: intent) else {
            fail(SlashIntent(raw)?.multiline == true ? String(localized: "此指令不支持多行输入。") : String(localized: "此指令不接受这些参数。"))
            return
        }
        if case .selector? = command.ui { optionsRequest += 1; return }
        isRunningCommand = true
        commandFailure = nil
        defer { isRunningCommand = false }
        let outcome: RuntimeCommandOutcome
        do { outcome = RuntimeCommandOutcome(try await repository.executeCommand(sessionId: session.id, request: request)) }
        catch { outcome = RuntimeCommandOutcome(transportFailure: error) }
        guard session.isValid else { return }
        if outcome.ok {
            let message = outcome.message.map { $0.count > 200 ? String($0.prefix(200)) + "…" : $0 }
            commandSuccess = CommandFeedback(title: outcome.state == .completed ? String(localized: "指令已完成。") : String(localized: "指令已接受，后台任务可能仍在进行。"), message: message)
            if let source = source ?? raw as String?, !source.isEmpty, session.composer.text == source { session.composer.text = ""; repository.draftDidChange(sessionID: session.id) }
        } else if outcome.state == .unknown {
            commandFailure = CommandFeedback(title: String(localized: "指令结果尚不确定"),
                message: [String(localized: "结果尚不确定，请先检查会话状态再决定是否重试。"), outcome.message].compactMap { $0 }.joined(separator: "\n"))
        } else {
            fail(outcome.message ?? String(localized: "无法执行指令。"))
        }
    }

    private func fail(_ message: String) {
        commandFailure = CommandFeedback(title: String(localized: "无法执行指令"), message: message)
    }

    /// The first visit does the network opening and the queue repair. Returning
    /// from another tab only re-attaches the UI; re-opening here is what made
    /// a tab switch feel like a fresh session (spinner + latest-page sync).
    func completeOpeningOnce() async {
        guard !hasCompletedOpening else { return }
        await prepareOpening()
        // A tab switch can cancel the view task mid-open; leave the model
        // unopened so the next appearance retries instead of showing a blank
        // page with no refresh.
        guard !Task.isCancelled else { return }
        await completeQueuedUploads()
        guard !Task.isCancelled else { return }
        // A failed open stays uncompleted so the next appearance can retry,
        // exactly like the old view-owned model did on every visit. The error
        // is already surfaced through `openingError`.
        if let openingError {
            ClientDiagnosticsLog.shared.record(
                kind: "session.open.retry_pending",
                sessionID: session.id,
                detail: ["error": openingError])
            return
        }
        hasCompletedOpening = true
    }

    /// The panes of this session that are on screen. The session model is
    /// shared by the Chat and Devices tabs; no visible pane means the
    /// presentation keeps data live but publishes at the covered cadence, so
    /// the mounted hidden page stops re-evaluating its body on every token
    /// while the reader scrolls another tab.
    @ObservationIgnored private var visiblePanes: Set<ChatPaneRole> = []

    func setPageVisible(_ visible: Bool, pane: ChatPaneRole) {
        let wasHidden = visiblePanes.isEmpty
        let changed: Bool
        if visible {
            changed = visiblePanes.insert(pane).inserted
        } else {
            changed = visiblePanes.remove(pane) != nil
        }
        let nowHidden = visiblePanes.isEmpty
        // Idempotent inside; a false call on an already-empty set still
        // installs the hidden cadence for a page built while off screen.
        timeline.setHiddenCadence(nowHidden)
        guard changed || wasHidden != nowHidden else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "session.page.cadence",
            sessionID: session.id,
            detail: ["hidden": nowHidden ? "1" : "0",
                     "panes": visiblePanes.map(\.rawValue).sorted().joined(separator: ",")])
    }

    /// Starts the long-lived observer once. It outlives the view's task so a
    /// tab switch keeps the repository observer (and the session socket)
    /// alive; releasing the model ends the run.
    func startLiveRun(sessionID: V2SessionID) {
        guard !liveRun.isRunning else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "session.live.start", sessionID: sessionID)
        let timeline = timeline
        let repository = repository
        liveRun.start {
            await timeline.run(sessionID: sessionID, repository: repository)
        }
    }

    /// Arms the transcript's opening position once. Returns true when the
    /// caller should land the fresh transcript at the bottom.
    func armOpeningPositionIfNeeded() -> Bool {
        guard !hasArmedOpeningPosition else { return false }
        hasArmedOpeningPosition = true
        return true
    }

    /// Whether this bridge must land at the bottom because the renderer
    /// changed since the model last placed a transcript. The other renderer
    /// builds a different item space, so an anchor saved in one cannot be
    /// restored in the other. Also remembers the mode this placement used.
    func takeOpeningRenderModeChange(_ mode: String) -> Bool {
        defer { placedOpeningRenderMode = mode }
        guard let placedOpeningRenderMode else { return false }
        return placedOpeningRenderMode != mode
    }

    func prepareOpening() async {
        if !timeline.hasPresentedSnapshot {
            isOpeningPrepared = false
            openingPositionSettled = false
        }
        openingRefreshCompleted = false
        openingError = nil
        // A memory-cached visit presents before any network read so the page is
        // usable immediately (D3). Present the same opening window the store
        // reads, so the later refresh cannot remove rows the reader sees. An
        // unconfirmed bubble counts as presentable content: the entry a
        // creation binds onto is empty but already carries it, and waiting for
        // the network left the page blank and replayed the entrance
        // (pp 2026-11-15).
        if session.isValid, let cached = repository.cached(sessionId: session.id),
           !cached.items.isEmpty || session.isLocalCreation || !session.pendingMessages.isEmpty {
            timeline.presentOpening(Array(cached.items.suffix(Self.openingWindow)),
                                    pendingMessages: session.pendingMessages)
            isOpeningPrepared = true
        }
        do {
            // Both cold and cached visits begin with one latest page. Older
            // records are added only by the user's explicit history requests.
            _ = try await repository.open(sessionId: session.id)
        } catch {
            guard !Task.isCancelled else { return }
            openingError = error.localizedDescription
            ClientDiagnosticsLog.shared.record(
                kind: "session.open.failed",
                sessionID: session.id,
                detail: ["error": error.localizedDescription])
        }
        guard session.isValid, !Task.isCancelled else { return }
        if let data = repository.cached(sessionId: session.id) {
            timeline.presentOpening(data.items, pendingMessages: session.pendingMessages)
        }
        isOpeningPrepared = true
        openingRefreshCompleted = true
    }

    /// The timeline reports its first opening return (or the bounded mask
    /// fallback expires). Display-only: it never gates data or connection work.
    func openingPositionDidSettle() {
        guard !openingPositionSettled else { return }
        openingPositionSettled = true
    }

    func setTakeover(_ enabled: Bool) async -> Bool {
        guard canChangeTakeover, session.metadata?.takeover != enabled else { return false }
        isWorking = true; takeoverError = nil
        defer { isWorking = false }
        do { try await repository.setTakeover(sessionId: session.id, enabled: enabled); return session.isValid }
        catch {
            guard session.isValid else { return false }
            takeoverUncertain = !V2ClientFailure.isDefiniteWriteRejection(error)
            takeoverError = takeoverUncertain ? String(localized: "接管状态尚未确认，请先刷新状态，避免重复操作。") : error.localizedDescription
            return false
        }
    }

    func refreshTakeover() async {
        await session.refresh()
        if session.runtime.isFresh { takeoverUncertain = false; takeoverError = nil }
    }

    func loadSettings() async {
        guard !isLoadingSettings, session.isValid else { return }
        guard session.runtime.isFresh else { settingsError = String(localized: "连接恢复后可更改对话选项。"); return }
        isLoadingSettings = true
        settingsError = nil
        defer { isLoadingSettings = false }
        do {
            let catalogs = try await repository.catalogs(sessionId: session.id, capabilities: session.runtime.capabilities)
            guard session.isValid, !Task.isCancelled else { return }
            settings.replace(ChatSettingsCatalog(catalogs), selections: currentSelections, defaults: false)
        } catch { if session.isValid { self.settingsError = error.localizedDescription } }
    }

    private var currentSelections: [V2RuntimeSelectionScope: V2SelectionID] {
        (session.runtime.state?.selections ?? [:]).compactMapValues { $0 }
    }

    /// Applies the sheet's selections. A model switch is "stop and switch"
    /// (pp 2026-10-05): the selection lands first and a turn that is running —
    /// or whose state cannot prove it is not — is interrupted right after it,
    /// so the next message starts under the new model.
    func applySettings() async -> Bool {
        guard !isWorking else { return false }
        // A stale projection cannot prove the offered selection still exists,
        // and the write-discipline gates are fail-closed by design. The
        // refusal is explicit — the sheet's own error surface — instead of a
        // silent no-op, and the background heal re-reads within a bounded
        // backoff, so the user can simply retry (red team F3).
        guard session.runtime.isFresh else {
            self.settingsError = String(localized: "连接恢复后可更改对话选项。")
            return false
        }
        isWorking = true
        defer { isWorking = false }
        do {
            // The server's own view (not `settings`, which `selectModel`
            // already flipped when the user picked): the note below must tell
            // a model switch from an effort-only change within one model.
            let modelBefore = settings.modelID(forSelection: currentSelections[.model])
            var switchedModel = false
            // Deterministic order (pp 2026-10-05): every selection — model
            // first, then a permission change riding along — lands before the
            // interrupt it implies.
            for scope in [V2RuntimeSelectionScope.model, .permission] {
                guard let value = settings.selections[scope], currentSelections[scope] != value else { continue }
                guard session.runtime.allows(scope == .model ? "catalog.model" : "catalog.permission") else {
                    throw V2ClientFailure(kind: .unavailable, message: String(localized: "This selection is currently unavailable."))
                }
                try await repository.setSelection(sessionId: session.id, scope: scope, selectionId: value)
                if scope == .model { switchedModel = true }
            }
            if switchedModel, let meta = session.metadata {
                // The selection landed on the server: remember it for the
                // next new session. A failed interrupt below does not undo
                // the write.
                selectionMemory.save(.init(modelID: settings.modelID, effortID: settings.rememberedReasoningID),
                                     connectorID: meta.connectorId, runtimeID: meta.effectiveRuntimeId)
            }
            if switchedModel {
                if needsInterruptAfterModelSwitch() {
                    // The model-switch flavor: stop the turn, spare the
                    // background agents it dispatched (per-task stop
                    // affordance). Every other stop keeps the all-stop
                    // semantics. This is a stop like any other: a pending
                    // steer must be resolved with the same outcomes, or the
                    // connector withdraws it while the bubble waits forever.
                    do {
                        let response = try await repository.interrupt(
                            sessionId: session.id,
                            preserveBackground: true
                        )
                        session.clearSteerAwaitingReply()
                        session.applySteerOutcomes(response?.result?["steerOutcomes"])
                    } catch {
                        // "Switched but not stopped": the selection is in, the
                        // turn keeps running under the old model. The real
                        // failure goes out on the existing error channel and
                        // the user can stop manually.
                        self.error = error.localizedDescription
                    }
                }
                // The note names a *model*: switching only the thinking effort
                // inside the same model interrupts the turn but announces
                // nothing (red team F8).
                if modelBefore != settings.model?.id {
                    announceModelSwitch()
                }
            }
            return session.isValid
        } catch {
            self.settingsError = error.localizedDescription
            settings.replace(settings.catalog, selections: currentSelections, defaults: false)
            return false
        }
    }

    /// The interrupt branch of a model switch: a turn in flight, or any state
    /// that cannot prove there is none (no state yet), gets an idempotent
    /// interrupt — an interrupt that finds no active turn answers 409, which
    /// the repository only treats as success when the last-known interrupt
    /// capability supports it. A runtime that cannot interrupt at all is not
    /// asked to: the attempt could only produce a capability refusal the user
    /// cannot act on (red team F2, DG-10).
    private func needsInterruptAfterModelSwitch() -> Bool {
        guard session.runtime.isFresh else { return true }
        guard let capability = session.runtime.capabilities?.capability(id: "session.interrupt"),
              capability.supported, capability.allowed else { return false }
        guard let status = session.runtime.state?.status else { return true }
        return status.isTurnInFlight || status == .unknown
    }

    /// The official-alignment transient for a switch — the same short note the
    /// CLI prints for its own model change, and it never mentions the
    /// interrupt that accompanies it.
    private func announceModelSwitch() {
        let title = settings.model?.option.title ?? String(localized: "默认模型")
        switchFeedback = CommandFeedback(title: String(localized: "已切换到 \(title)"), message: nil)
    }

    // MARK: Context usage

    /// The runtime's latest context-window answer (live, or the connector's
    /// durable last-known summary served as `.cache`). `nil` until a read
    /// lands. Detail lists are present only when the runtime reports them
    /// (codex answers summary-only).
    private(set) var contextUsage: V2ContextUsage?
    /// The client-side estimate from the loaded timeline — the ring's
    /// last-resort fallback for a cold session, an offline connector, or a
    /// runtime that cannot answer. Computed from the presented rows at read
    /// time (not snapshotted), so it follows rows as they land — the page's
    /// first frame has none.
    var estimatedContextUsage: V2ContextUsage? {
        // Memoised: the page body reads this on every re-evaluation (ring +
        // menu label), and an uncached read maps every loaded row — b1883's
        // 3000-row session logged ~84 reads of 2–12 ms in 2 s. A read also
        // registered the body on every row's `value`. The cache key is the
        // presentation's own revisions plus the row count; while text
        // streams (`flushRevision` moving alone) a recompute waits at least
        // a second, since the estimate only moves when a finished message
        // brings a new usage figure.
        let key = ContextEstimateKey(
            window: timeline.windowRevision,
            count: timeline.rows.count,
            catalog: catalogWindowForEstimate)
        let flush = timeline.flushRevision
        let now = CACurrentMediaTime()
        if let memo = contextEstimateMemo, memo.key == key,
           memo.flush == flush || now - memo.at < 1.0 {
            return memo.value
        }
        let usage = computeEstimatedContextUsage()
        contextEstimateMemo = ContextEstimateMemo(
            key: key, flush: flush, at: now, value: usage)
        if let usage { ChatHeaderContextMemo.shared.remember(usage, for: session.id) }
        return usage
    }

    private struct ContextEstimateKey: Equatable {
        let window: Int
        let count: Int
        let catalog: Int?
    }

    private struct ContextEstimateMemo {
        let key: ContextEstimateKey
        let flush: Int
        let at: CFTimeInterval
        let value: V2ContextUsage?
    }

    @ObservationIgnored private var contextEstimateMemo: ContextEstimateMemo?

    private func computeEstimatedContextUsage() -> V2ContextUsage? {
        let started = CACurrentMediaTime()
        let rows = timeline.rows
        let usage = ContextUsageEstimate.resolve(
            items: rows.map(\.value),
            catalogWindow: catalogWindowForEstimate
        )
        // The page body reads this on every re-evaluation (ring + menu
        // label), and it maps every loaded row per read. b1694's switch
        // windows caught it on the main thread inside a freeze; log the
        // reads that cost real time so the next log says whether it owns
        // the stall or only rides along.
        let ms = (CACurrentMediaTime() - started) * 1000
        if ms >= 2 {
            ClientDiagnosticsLog.shared.record(
                kind: "context.estimate",
                sessionID: session.id,
                detail: ["ms": String(format: "%.1f", ms),
                         "rows": String(rows.count)],
                dedupe: false)
        }
        return usage
    }
    /// What the ring and sheet render: live (or cached) first, estimate second.
    var displayedContextUsage: V2ContextUsage? {
        if let live = contextUsage ?? estimatedContextUsage { return live }
        // b1926: a fresh page model for a session shown before starts with no
        // reading (the live read and the rows both land after the first
        // frame), so the slot showed the new-session folder for 0.3–0.8 s.
        // The last reading this session's header showed stands in until one
        // lands. Switch: `ChatHeaderImmediateSessionState.enabled`.
        guard ChatHeaderImmediateSessionState.enabled else { return nil }
        return ChatHeaderContextMemo.shared.lastKnown(for: session.id)
    }
    /// A read is in flight; the sheet shows its spinner from this.
    private(set) var isRefreshingContextUsage = false
    /// The last read failure. The ring keeps its previous value; the sheet
    /// surfaces this next to the refresh control.
    private(set) var contextUsageError: String?
    /// Newest ask wins: a sheet's `full` read supersedes a summary still in
    /// flight from the page-open trigger instead of being dropped.
    @ObservationIgnored private var contextUsageRequest: UUID?
    /// Uptime of the last successful automatic (`summary`) read. Capability
    /// pushes repeat around every turn, so bursts inside this window reuse the
    /// value already on screen instead of firing another RPC.
    @ObservationIgnored private var lastAutomaticContextRefreshAt: TimeInterval = 0
    private static let automaticContextRefreshInterval: TimeInterval = 1.5
    /// Selected model's catalog window for the estimate, refreshed when the
    /// selection changes (the first page-open read can predate the state).
    private var catalogWindowForEstimate: Int?
    private var catalogReadSelection: V2SelectionID?

    /// Whether this session's runtime advertises the capability at all.
    var supportsContextUsage: Bool {
        guard let capability = session.runtime.capabilities?
            .capability(id: "session.context_usage") else { return false }
        return capability.supported && capability.available && capability.allowed
    }

    /// The live ask: `summary` for the ring's refresh points (page open, turn
    /// end), `full` when the sheet opens — the runtime's own per-category
    /// counting pass, which is more expensive and only worth it there.
    func refreshContextUsage(
        sessionID: V2SessionID,
        detail: V2ContextUsageDetail = .summary
    ) async {
        if supportsContextUsage {
            if detail == .summary,
               ProcessInfo.processInfo.systemUptime - lastAutomaticContextRefreshAt
                   < Self.automaticContextRefreshInterval {
                await refreshEstimatedContextUsage(sessionID: sessionID)
                return
            }
            let request = UUID()
            contextUsageRequest = request
            isRefreshingContextUsage = true
            defer {
                if contextUsageRequest == request { isRefreshingContextUsage = false }
            }
            do {
                let usage = try await repository.contextUsage(
                    sessionId: sessionID,
                    usageDetail: detail
                )
                guard session.isValid, contextUsageRequest == request else { return }
                // A background summary must not downgrade a breakdown the
                // sheet's full read already landed.
                if detail == .summary,
                   let existing = contextUsage,
                   existing.hasBreakdown,
                   !usage.hasBreakdown,
                   usage.model == existing.model {
                    return
                }
                contextUsage = usage
                ChatHeaderContextMemo.shared.remember(usage, for: session.id)
                contextUsageError = nil
                if detail == .summary {
                    lastAutomaticContextRefreshAt = ProcessInfo.processInfo.systemUptime
                }
                return
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                guard contextUsageRequest == request else { return }
                // Keep the last good reading; the estimate below keeps the
                // ring visible and the next trigger retries.
                contextUsageError = String(localized: "读取上下文用量失败")
            }
        } else {
            contextUsageError = nil
        }
        await refreshEstimatedContextUsage(sessionID: sessionID)
    }

    /// The fallback half: keep the catalog window in step with the selected
    /// model. The estimate itself is a computed property; this only refreshes
    /// the window the rows may lack (the first page-open read can predate the
    /// runtime state, so a later trigger retries with the real selection).
    private func refreshEstimatedContextUsage(sessionID: V2SessionID) async {
        guard let selection = currentSelections[.model] else { return }
        if catalogReadSelection == selection, catalogWindowForEstimate != nil {
            return
        }
        if let catalogs = try? await repository.catalogs(
            sessionId: sessionID,
            capabilities: session.runtime.capabilities
        ) {
            catalogWindowForEstimate = ContextUsageEstimate.catalogWindow(
                catalogs,
                selection: selection
            )
            catalogReadSelection = selection
        }
    }

    // MARK: Send queue

    /// Whether the composer's queue key may commit the draft. An enqueue is a
    /// purely local act — it must not wait on the turn to end, but it does need
    /// the session to still permit a send (freshness + capability) so the
    /// message can actually be drained when its turn comes.
    var canQueueSend: Bool { session.permitsQueuedSend && session.isValid }

    // MARK: Pending-send stack (PendingSendStack)

    /// The composer's send key is live while offline because the send will be
    /// queued, not sent (`send` routes it). Always false with the kill switch
    /// off, so the composer keeps its old disabled-offline key.
    var acceptsOfflineSend: Bool { session.permitsOfflineQueuedSend }

    /// The waiting messages the pending stack draws, oldest first: queue items
    /// that have not taken the wire. From `.sending` on, a drained message is
    /// the normal optimistic pending bubble in the timeline (same id), so it
    /// leaves the stack in the same apply that stages that bubble. Empty with
    /// the kill switch off (the timeline tail draws the queue then).
    var pendingStackItems: [V2QueuedMessage] {
        guard PendingSendStack.enabled else { return [] }
        let items = session.sendQueue.items
        guard !items.isEmpty else { return [] }
        let staged = Set(session.pendingMessages.map(\.id))
        return items.filter { $0.state == .queued && !staged.contains($0.id) }
    }

    /// Bumped when a recall is refused; the stack plays a warning haptic on it.
    private(set) var recallRefusalTick = 0

    /// The pending stack's 撤回发送. Returns whether the message came back to
    /// the composer; a refusal is explained on the page's error channel.
    @discardableResult func recallQueuedMessage(id: String) -> Bool {
        switch session.recallQueuedMessage(id: id) {
        case .recalled:
            return true
        case .inFlight, .alreadySent:
            recallRefusalTick += 1
            refuse(String(localized: "这条消息已在发送，无法撤回。"))
            return false
        case .notFound:
            return false
        }
    }

    /// Commits the composer to the queue because the send path is down: the
    /// composer clears and the message waits in the pending stack. Attachments
    /// are not uploaded while offline (the attempt could only fail and pause
    /// the queue with a sticky reason); `resumeSendQueueAfterReconnect`
    /// finishes them when the path comes back.
    private func enqueueOfflineDraft() {
        guard let item = session.enqueueDraft() else {
            surfaceBlockedSendIfNeeded()
            return
        }
        queueEnqueueTick += 1
        guard !item.isUploadComplete, !session.isSendPathOffline else { return }
        Task {
            // Through the single flight: an enqueue that lands while another
            // pass is uploading must not send the same attachment twice.
            await completeQueuedUploads()
            session.evaluateSendQueue()
        }
    }

    /// Whether the running turn can take this draft as a steering message.
    /// Text alone is always steerable; a draft carrying attachments only when
    /// the runtime declares its steer path accepts them
    /// (`session.steer.parameters.attachments`), otherwise the queue is the
    /// path for that draft.
    var canSteerSend: Bool {
        isComposerStreaming && session.canSteerMessage
            && (session.composer.attachments.isEmpty || session.steerAcceptsAttachments)
    }

    /// Commit the editor's draft as a steering message. The send key already
    /// decided steering is the chosen delivery; anything it cannot steer
    /// falls back to the queue instead of dropping the draft.
    func steerComposer() async {
        // Falling back must be visible when the queue cannot take it either:
        // a silent return would swallow the tap.
        func fallBackToQueue() async {
            guard canQueueSend else {
                refuse(String(localized: "当前无法发送消息，请稍后再试。"))
                return
            }
            await enqueueComposer()
        }
        guard canSteerSend else {
            await fallBackToQueue()
            return
        }
        // A long typed message becomes a file before it takes the wire, the
        // same conversion the normal send does: the steer bubble stays a
        // file card instead of one giant bubble (the 2026-10-31 height
        // incident), and the model reads the saved text at its next tool
        // boundary. A runtime that cannot steer attachments keeps the queue
        // for exactly this draft.
        if LongMessageAttachmentPolicy.decidePaste(
            session.composer.text,
            existingAttachmentCount: session.composer.attachments.count,
            delivery: attachmentDelivery) == .attachment {
            // A long paste must never ride the turn as one giant bubble (the
            // 2026-10-31 height incident). When the runtime cannot steer
            // attachments, the queue keeps that protection instead.
            guard session.steerAcceptsAttachments,
                  let converted = LongMessageAttachmentPolicy.makeAttachment(
                      from: session.composer.text,
                      existingAttachmentCount: session.composer.attachments.count) else {
                await fallBackToQueue()
                return
            }
            session.composer.text = ""
            session.composer.attachments.append(converted)
        }
        let text = session.composer.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !session.composer.attachments.isEmpty else { return }
        session.draft = text
        _ = await session.sendDraft(delivery: .steer) { pending in
            for attachment in pending.attachments where attachment.uploaded == nil {
                let uploaded = try await self.attachments.upload(sessionId: self.session.id, attachments: [attachment.local])
                guard self.session.isValid, !Task.isCancelled else { throw CancellationError() }
                guard let file = uploaded.first else { throw HTTPError.invalidResponse }
                pending.bindUpload(file, localID: attachment.id)
                self.session.attachmentPreviews.remember(pending.attachments, clientID: pending.id)
                self.repository.draftDidChange(sessionID: self.session.id)
            }
        }
        surfaceBlockedSendIfNeeded()
    }
    /// Increments once per successful enqueue. The View observes it as the
    /// trigger for the light-impact haptic (`.sensoryFeedback`), so the message
    /// that arrives at the editor is the same one the queue accepted.
    private(set) var queueEnqueueTick = 0

    /// Commits the editor's current draft into the queue. The draft is already
    /// mirrored onto `session.composer` by the editor's commit; this reads it,
    /// builds the queued message, clears the composer, and returns so the View
    /// can play its haptic. The eager attachment upload runs in the background
    /// so the tap never waits on the network.
    func enqueueComposer() async {
        // Only text opens the queue key: an attachment-only draft keeps the
        // stop key, so it must not sneak into the queue through a keyboard
        // commit either.
        guard canQueueSend,
              !session.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        // The queue is another way a long paste leaves the composer; convert
        // it here too, before the editor's committed text reaches the bubble.
        if LongMessageAttachmentPolicy.decidePaste(
            session.composer.text,
            existingAttachmentCount: session.composer.attachments.count,
            delivery: attachmentDelivery) == .attachment,
           let attachment = LongMessageAttachmentPolicy.makeAttachment(
               from: session.composer.text,
               existingAttachmentCount: session.composer.attachments.count) {
            session.composer.text = ""
            session.composer.attachments.append(attachment)
        }
        guard let item = session.enqueueDraft() else {
            surfaceBlockedSendIfNeeded()
            return
        }
        queueEnqueueTick += 1
        Task {
            // Through the single flight: an enqueue that lands while another
            // pass is uploading must not send the same attachment twice.
            await completeQueuedUploads()
            // The upload may have been the last closed gate; give the queue its
            // turn now instead of waiting for the next frame.
            session.evaluateSendQueue()
        }
    }

    /// The banner's retry: re-run any incomplete uploads, clear the explicit
    /// pause, and let the session evaluate a drain. A retry while still offline
    /// keeps the offline pause in force — it does not bypass reachability.
    func retrySendQueue() async {
        await completeQueuedUploads()
        // `completeQueuedUploads` pauses the queue when an upload still fails;
        // resuming here must not clear that pause. Clear and re-arm it in one
        // step, before any evaluation, so a half-complete queue keeps the
        // banner (and its reason) instead of flashing a drain it cannot finish.
        let rearm = session.sendQueue.items.contains { !$0.isUploadComplete } ? session.sendQueue.explicitPause : nil
        session.sendQueue.resume()
        if let rearm { session.sendQueue.pause(rearm) }
        session.localWorkDidChange()
        session.evaluateSendQueue()
    }

    /// Single flight for `resumeSendQueueAfterReconnect`: two quick
    /// reconnects must not upload the same attachment twice. A reconnect that
    /// lands while a pass is still running asks for one more pass instead of
    /// being dropped — the queue may have gained a message in between, and a
    /// dropped pass would leave it stuck behind an offline pause until the
    /// user taps retry.
    @ObservationIgnored private var isResumingSendQueue = false
    @ObservationIgnored private var resumeSendQueueRerunRequested = false

    /// The send path came back (`V2SessionModel.onSendPathRestored`). Uploads
    /// were never attempted offline (they could only fail and pin a sticky
    /// pause), so finish them now and let the head pass the drain's upload
    /// gate; a sticky offline pause left by a failed upload is lifted the way
    /// the old banner's retry did. A failure pause still waits for the user.
    /// Kill switch off: nothing, exactly the old behaviour.
    func resumeSendQueueAfterReconnect() async {
        guard PendingSendStack.enabled, session.isValid,
              !session.isSendPathOffline else { return }
        if isResumingSendQueue {
            resumeSendQueueRerunRequested = true
            return
        }
        isResumingSendQueue = true
        defer { isResumingSendQueue = false }
        repeat {
            resumeSendQueueRerunRequested = false
            if session.sendQueue.explicitPause == .offline {
                await retrySendQueue()
            } else if session.sendQueue.items.contains(where: { !$0.isUploadComplete }) {
                await completeQueuedUploads()
            }
        } while resumeSendQueueRerunRequested && session.isValid && !session.isSendPathOffline
    }

    /// Single flight for the queued-attachment pass. Opening the page, a
    /// reconnect, the banner's retry and an enqueue's eager upload can
    /// overlap; two concurrent passes upload the same attachment twice and
    /// can pause the queue for a failure the other pass was about to clear. A
    /// caller that arrives mid-pass joins it and asks for one more pass
    /// afterwards, since the queue can gain a message while the pass iterates
    /// its snapshot.
    @ObservationIgnored private var queuedUploadsPass: Task<Void, Never>?
    @ObservationIgnored private var queuedUploadsRerunRequested = false

    /// Test-visible: a join has asked the running pass for one more pass.
    /// Lets a test observe that the joiner really joined instead of sleeping.
    var queuedUploadsRerunPending: Bool { queuedUploadsRerunRequested }

    /// Uploads every queued message's remaining attachments. A failure pauses
    /// the queue with the failure reason (the banner is the only outlet for it,
    /// so no toast is raised here); a clean pass lets the session evaluate a
    /// drain. Called after a connect/foreground too, to finish uploads that
    /// began while offline.
    func completeQueuedUploads() async {
        if let pass = queuedUploadsPass {
            queuedUploadsRerunRequested = true
            await pass.value
            return
        }
        let pass = Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                self.queuedUploadsRerunRequested = false
                var failed = false
                for item in self.session.sendQueue.items where !item.isUploadComplete {
                    // A failed upload pauses the queue; stop here and leave
                    // the rest.
                    if await self.uploadQueuedAttachments(item) == false {
                        failed = true
                        break
                    }
                }
                // A failure owns the pause. The attempt that just failed IS
                // the joiner's attempt (their entrance landed mid-flight), so
                // a rerun must not retry the same upload immediately.
                if failed || !self.queuedUploadsRerunRequested || !self.session.isValid {
                    self.queuedUploadsPass = nil
                    if !failed { self.session.evaluateSendQueue() }
                    return
                }
            }
        }
        queuedUploadsPass = pass
        await pass.value
    }

    /// Uploads one queued message's missing attachments, mirroring the send
    /// path's upload closure. Returns whether every attachment landed; a
    /// failure pauses the queue and reports false. Uploading never sends: the
    /// drain is a separate, gated step.
    @discardableResult
    private func uploadQueuedAttachments(_ item: V2QueuedMessage) async -> Bool {
        do {
            for attachment in item.attachments where attachment.uploaded == nil {
                let uploaded = try await attachments.upload(sessionId: session.id, attachments: [attachment.local])
                guard session.isValid, !Task.isCancelled else { throw CancellationError() }
                guard let file = uploaded.first else { throw HTTPError.invalidResponse }
                session.bindQueueUpload(itemID: item.id, localID: attachment.id, file: file)
                repository.draftDidChange(sessionID: session.id)
            }
            return true
        } catch {
            guard session.isValid, !Task.isCancelled else { return false }
            // A lost path reads as a connection problem, not a send failure:
            // otherwise a retry while offline would relabel the banner with a
            // send-failure reason the user never hit.
            let failure = V2ClientFailure(error)
            session.sendQueue.pause(failure.kind == .offline ? .offline : .failure(failure.message))
            session.localWorkDidChange()
            return false
        }
    }

    func send(_ text: String, allowsCommands: Bool = true) async {
        // One-shot: every send path clears it, so a refused send or a retry
        // can never start a flight from a stale composer rectangle.
        let flightSource = pendingFlightSourceRect
        let flightProvider = pendingFlightSourceProvider
        pendingFlightSourceRect = nil
        pendingFlightSourceProvider = nil
        if allowsCommands, let command = await catalogCommand(for: text),
           !command.isInsertCommand {
            session.composer.text = text
            await runCommand(command, raw: text)
            return
        }
        // PendingSendStack: with the send path down, a send the queue can hold
        // is committed to it instead of being refused. Off by kill switch, in
        // which case this is exactly the old `canSend` gate.
        let queuesOffline = !session.canSend && session.permitsOfflineQueuedSend
        guard !isWorking, session.canSend || queuesOffline, !session.composer.isComposing else { return }
        let draft = session.composer
        var outgoingText = text
        // A paste converted while delivery was unknown, on a runtime that
        // turns out not to accept files: fold the policy card back into text
        // (inside the editor budget) so the draft is not a dead end.
        if attachmentDelivery == .unavailable,
           draft.text.isEmpty,
           draft.attachments.count == 1,
           let attachment = draft.attachments.first,
           let restoredText = LongMessageAttachmentPolicy.textFromLongMessageAttachment(attachment) {
            draft.attachments.removeAll()
            draft.text = restoredText
            outgoingText = restoredText
        }
        // A pasted log is cheaper as a file than as a chat bubble; the normal
        // attachment upload carries it to the agent. A runtime that explicitly
        // cannot carry files keeps the text instead — it is already inside the
        // editor budget, and a card it could never send would be a dead end.
        switch LongMessageAttachmentPolicy.decidePaste(
            outgoingText,
            existingAttachmentCount: draft.attachments.count,
            delivery: attachmentDelivery) {
        case .attachment:
            if let attachment = LongMessageAttachmentPolicy.makeAttachment(
                from: outgoingText,
                existingAttachmentCount: draft.attachments.count) {
                draft.text = ""
                draft.attachments.append(attachment)
            } else {
                draft.text = outgoingText
            }
        case .insert:
            draft.text = outgoingText
        case .refused:
            refuse(String(localized: "内容过长，无法发送。请分段发送或添加为文件。"))
            return
        }
        let selected = draft.attachments
        // Offline, `canAttach` is false only because the facts are stale; the
        // queue uploads on reconnect, and a runtime that said it cannot take
        // files (`attachmentDelivery == .unavailable`) is still refused.
        guard selected.isEmpty || canAttach || (queuesOffline && attachmentDelivery != .unavailable) else {
            refuse(String(localized: "当前无法发送带附件的消息，请稍后再试。"))
            return
        }
        if queuesOffline {
            enqueueOfflineDraft()
            return
        }
        isWorking = true
        error = nil
        defer { isWorking = false }
        _ = await session.sendDraft { pending in
                // The pending record exists before the request leaves; start
                // the flight here so the copy is airborne while the server
                // round-trip runs, not after the ack (official begins on the
                // send tap). Attachment sends keep the in-place entrance.
                if let flightSource, pending.attachments.isEmpty, !self.session.isLocalCreation {
                    self.sendFlight.begin(sessionID: self.session.id, pendingID: pending.id,
                                          text: pending.content, source: flightSource,
                                          style: .current, sourceProvider: flightProvider)
                }
                for attachment in pending.attachments where attachment.uploaded == nil {
                    let uploaded = try await self.attachments.upload(sessionId: self.session.id, attachments: [attachment.local])
                    guard self.session.isValid, !Task.isCancelled else { throw CancellationError() }
                    guard let file = uploaded.first else { throw HTTPError.invalidResponse }
                    pending.bindUpload(file, localID: attachment.id)
                    self.session.attachmentPreviews.remember(pending.attachments, clientID: pending.id)
                    self.repository.draftDidChange(sessionID: self.session.id)
                }
        }
        surfaceBlockedSendIfNeeded()
    }

    /// Explains a send the session refused because an identical message's
    /// outcome is still unknown. The refusal used to be a silent no-op that
    /// left the user guessing (2026-10-27 report: the message only left after
    /// the user manually deleted a period).
    private func surfaceBlockedSendIfNeeded() {
        guard session.blockedSendPendingID != nil else { return }
        refuse(String(localized: "有相同内容的消息结果尚未确认，已阻止重复发送。请先处理那条发送记录，或修改内容后再发。"))
    }

    /// Refuses the current action and bumps the tick so the explanation can
    /// re-open on every tap, not only when its copy changes.
    private func refuse(_ message: String) {
        error = message
        blockedSendTick += 1
    }

    /// Sends a failed record's payload again. A running turn takes the queue
    /// like any other composer commit; otherwise the record is retired and the
    /// payload is sent as a fresh message. Retiring happens only after every
    /// gate is open, and the payload sits in the composer first, so no early
    /// return can lose it.
    func retryPendingMessage(_ pending: V2PendingMessage) async {
        guard session.isValid else { return }
        // The payload is written into the composer; that is only safe when the
        // editor is empty or already holds this exact record (its usual state:
        // a failed send refills the draft).
        let sameAsRecord = session.composer.text == pending.content
            && session.composer.attachments.map(\.id) == pending.localAttachmentIDs
        guard session.composer.text.isEmpty || sameAsRecord else {
            refuse(String(localized: "请先清空输入框，再重新发送这条记录。"))
            return
        }
        if isComposerStreaming {
            // The queue has its own capability gate; a stale or unsupported
            // runtime must not take a row that could never drain.
            guard canQueueSend else {
                refuse(String(localized: "Wait for the session to reconnect before sending."))
                return
            }
            session.dismissPendingMessage(id: pending.id)
            session.draft = pending.content
            session.composer.attachments = pending.attachments
            session.draftAttachmentIDs = pending.attachmentIDs
            guard let item = session.enqueueDraft() else {
                surfaceBlockedSendIfNeeded()
                return
            }
            queueEnqueueTick += 1
            Task {
                // Through the single flight: an enqueue that lands while
                // another pass is uploading must not upload twice.
                await completeQueuedUploads()
                session.evaluateSendQueue()
            }
            return
        }
        guard !isWorking, session.canSend, !session.composer.isComposing else {
            refuse(String(localized: "Wait for the session to reconnect before sending."))
            return
        }
        // `send` refuses attachments after this point would have retired the
        // record; fold that gate in so the payload is never left behind a
        // deleted row.
        guard pending.attachments.isEmpty || canAttach else {
            refuse(String(localized: "当前无法发送带附件的消息，请稍后再试。"))
            return
        }
        session.dismissPendingMessage(id: pending.id)
        session.draft = pending.content
        session.composer.attachments = pending.attachments
        session.draftAttachmentIDs = pending.attachmentIDs
        // A record whose text starts with "/" was sent as plain text; resending
        // it must not turn into a command invocation now.
        await send(pending.content, allowsCommands: false)
    }

    /// Stop is idempotent on the server (an already-finished turn answers 409,
    /// which the repository treats as success), so the tap always becomes a
    /// real attempt and every outcome lands on the existing error channel
    /// instead of a silent no-op — including while the projection is stale,
    /// when the ability to stop matters most.
    ///
    /// §A3 flip: the manual stop now asks the runtime to spare background
    /// work (`preserveBackground: true`), matching the terminal's Esc — a
    /// running SubAgent survives the turn stop and is stopped individually
    /// from its own control. This lands in the same version as those controls
    /// (the batch's release rule): without them a spared task would have no
    /// way to be stopped.
    func interrupt() async {
        guard !isWorking else { return }
        // The working pose and the running step's failure mark settle at the
        // tap — both are the user's own decision made visible. The notice is
        // deliberately *not* drawn here: its anchor is the stopped turn's last
        // row, and that row is still being written while the turn unwinds, so
        // an early card moved down when the final row landed (device
        // 2026-11-14). It appears once, from the connector's durable stamp, at
        // its final place. Only the composer's send window waits for the
        // accepted ack.
        session.runtime.beginStopRequest()
        var steerOutcomes: JSONValue?
        let stopped = await perform {
            let response = try await self.repository.interrupt(
                sessionId: self.session.id,
                preserveBackground: true
            )
            steerOutcomes = response?.result?["steerOutcomes"]
        }
        session.runtime.endStopRequest()
        if stopped {
            // The stop ended this turn's reply window for any steer it held;
            // the runtime's own verdict then resolves each bubble.
            session.clearSteerAwaitingReply()
            session.applySteerOutcomes(steerOutcomes)
            // A stop the server acknowledged can orphan a send whose echo the
            // interrupted turn never produced; hand that payload back to the
            // editor instead of leaving a zombie row and a permanent working
            // state (pp 2026-11-20).
            Task { [session] in await session.reclaimUnconfirmedPendingsAfterStop() }
        }
    }

    /// Stops one running SubAgent task (§A3). One tap per task: a second tap
    /// while the control is in flight is not a second request. The in-flight
    /// form is released by the card's terminal event (the task leaves the
    /// live set, so its control disappears) or, when that frame never lands,
    /// by the bounded release — never by a local optimistic rewrite.
    func stopSubagent(taskID: String) async {
        guard session.isValid, !stoppingSubagentTaskIDs.contains(taskID) else { return }
        stoppingSubagentTaskIDs.insert(taskID)
        let release = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: subagentStopReleaseDelay)
            guard !Task.isCancelled else { return }
            stoppingSubagentTaskIDs.remove(taskID)
            subagentStopReleases[taskID] = nil
        }
        subagentStopReleases[taskID] = release
        let reachedServer = await perform { try await self.repository.stopSubagent(sessionId: self.session.id, taskId: taskID) }
        guard !reachedServer else { return }
        // The attempt never reached the server (or the model was busy): roll
        // the in-flight form back so the tap is never a dead end. A real
        // failure already went out on the existing error channel.
        release.cancel()
        subagentStopReleases[taskID] = nil
        stoppingSubagentTaskIDs.remove(taskID)
    }

    /// - Parameter dismissOnSend: the question card stands in for the
    ///   composer, so it hands the screen back at tap time instead of waiting
    ///   for the write's reconcile round and the server's notice event — that
    ///   wait read as a pause before the collapse (pp 2026-11-20). A failed
    ///   write puts the card back.
    func respond(notice: SessionNoticeModel, action: V2RuntimeNoticeAction,
                 dismissOnSend: Bool = false) async {
        guard !isWorking, notice.canRespond(fresh: session.runtime.isFresh),
              notice.notice.actions.contains(action), notice.hasValidInput(for: action) else { return }
        let input = notice.payload(for: action)
        notice.begin(actionID: action.id)
        if dismissOnSend { notice.dismissLocally() }
        isWorking = true
        defer { isWorking = false }
        do {
            try await repository.respond(sessionId: session.id, noticeId: notice.id, actionId: action.id, input: input)
            notice.accepted()
            if notice.submission == .accepted { responseRevision += 1 }
        } catch { notice.fail(error) }
    }

    @discardableResult func perform(_ operation: () async throws -> Void) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do { try await operation(); return session.isValid }
        catch { if session.isValid { self.error = error.localizedDescription }; return false }
    }

    func download(_ fileID: String) async throws -> Data {
        try await attachments.download(sessionId: session.id, fileId: fileID)
    }

    /// The official Read detail's "Load full file": read the workspace file
    /// through the connector RPC. The Read row's `readMetadata.filePath` is an
    /// absolute path; the server resolves an absolute POSIX path as-is.
    func readFullFile(path: String, maxBytes: Int = 4_194_304) async throws -> V2WorkspaceTextResponse {
        guard let files, let meta = session.metadata else {
            throw V2ClientFailure(kind: .unavailable,
                                  message: String(localized: "无法加载完整文件。"))
        }
        guard meta.connectorStatus == .online,
              session.network.availability != .offline else {
            throw V2ClientFailure(kind: .offline,
                                  message: String(localized: "设备或网络已离线"))
        }
        return try await files.readText(connectorId: meta.connectorId,
                                        root: meta.cwd ?? ".",
                                        path: path, maxBytes: maxBytes)
    }

    func thumbnail(for file: V2AttachmentContent) async throws -> Data? {
        if let cached = session.attachmentPreviews.preview(for: file) { return cached }
        guard session.isValid, file.isImage, (file.size ?? 0) <= 25 * 1024 * 1024 else { return nil }
        let preview: Data?
        if file.readsFromDevice, let path = file.devicePath, let files, let meta = session.metadata {
            guard meta.connectorStatus == .online, session.network.availability != .offline else {
                throw V2ClientFailure(kind: .offline, message: String(localized: "设备或网络已离线"))
            }
            let downloaded = try await files.download(connectorId: meta.connectorId, root: file.root ?? meta.cwd ?? ".",
                entry: V2WorkspaceEntry(name: file.name ?? (path as NSString).lastPathComponent, path: path, type: "file", size: file.size, modifiedAt: nil))
            preview = await Task.detached(priority: .utility) { ChatImageThumbnail.make(url: downloaded.url) }.value
        } else if let id = file.fileId, !id.hasPrefix("local:") {
            let data = try await download(id)
            preview = await Task.detached(priority: .utility) { ChatImageThumbnail.make(data: data) }.value
        } else { return nil }
        try Task.checkCancellation()
        guard session.isValid else { return nil }
        if let preview { session.attachmentPreviews.cache(preview, for: file) }
        return preview
    }
}

struct CommandFeedback: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String?
}
