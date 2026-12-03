import Foundation

// The chat profile's step model.
//
// A step group is one run of consecutive reasoning/tool rows between body text
// (or a turn boundary): the shape the official Chat page renders as a single
// `CollapsedStepsRow` — while it runs the row shows the group's last item, and
// when it settles the row shows a summary; the ordered steps live in the
// detail sheet (`EVIDENCE/round29/chat-thinking-tool-dots-1.261023.20.md` §2,
// addendum §J). The Code profile keeps its own merged model in
// `CodeMessageTimeline`; nothing here is used on that path.
//
// Deliberately nonisolated and free of SwiftUI: the gate and the unit tests
// build these values without the timeline model.

nonisolated enum TimelineStep: Identifiable, Hashable {
    case thinking(id: String, text: String, status: V2TimelineItemStatus)
    case tool(call: CodeToolCall)

    var id: String {
        switch self {
        case let .thinking(id, _, _): return id
        case let .tool(call): return call.id
        }
    }

    var status: V2TimelineItemStatus {
        switch self {
        case let .thinking(_, _, status): return status
        case let .tool(call): return call.item.status
        }
    }

    /// The client-wide `isActive` predicate, spelled out here because this
    /// enum is `nonisolated` and the shared extension is MainActor-isolated
    /// under the package's default isolation. `.unknown` proves nothing and
    /// must not keep a row in the running pose forever.
    var isRunning: Bool {
        switch status {
        case .pending, .running, .waitingApproval: return true
        case .done, .failed, .cancelled, .interrupted, .hidden, .unknown: return false
        }
    }

    var thinkingText: String? {
        guard case let .thinking(_, text, _) = self else { return nil }
        return text
    }

    var toolCall: CodeToolCall? {
        guard case let .tool(call) = self else { return nil }
        return call
    }

    /// The one line the live row shows for a thinking step: the last non-empty
    /// line of the thinking text. AA substitutes the thinking body for the
    /// official summary, which the wire does not carry (pp 2026-10-29); an
    /// empty text yields nil and the view falls back to its running label.
    var liveThinkingLine: String? {
        guard let thinkingText, !thinkingText.isEmpty else { return nil }
        // Scan back from the tail one line at a time: the signature asks for
        // this on every streaming refresh, so it must not split/allocate the
        // whole (possibly long) text.
        var end = thinkingText.endIndex
        while true {
            let newline = thinkingText[..<end].lastIndex(of: "\n")
            let start = newline.map { thinkingText.index(after: $0) } ?? thinkingText.startIndex
            let line = String(thinkingText[start..<end])
                .trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return line }
            guard let newline else { return nil }
            end = newline
        }
    }
}

nonisolated struct TimelineStepGroup: Identifiable, Hashable {
    let id: String
    let steps: [TimelineStep]
    /// The settled row's counts, computed when the group is built.
    ///
    /// The row body used to call `TimelineStepSummarizer.summary` on every
    /// evaluation — one `CodeToolLabelPlan` (including its diff-line scan) per
    /// step, inside the frame that scrolls the row in. That was the per-entry
    /// cost of a tool row. Same values, computed once at apply time.
    var summary: TimelineStepSummary = TimelineStepSummary()

    /// True when any row of this group carries the connector's durable
    /// `content.turnInterrupted` marker.
    ///
    /// Such a group belongs to a stopped turn and is residue even if a *new*
    /// turn is already streaming: the adapter can still name it as the live
    /// tail in the window between the new turn's start and its first own row
    /// (queued-send handoff, device 2026-11-14). A plain mid-turn tool failure
    /// has no marker, so it keeps the live pose while the turn runs.
    var hasInterruptedStep = false

    var isRunning: Bool { steps.contains { $0.isRunning } }

    /// Whether a dispatched background agent is still working (pp 2026-11-19).
    ///
    /// The settled row borrows the activity row's sweep while this is true:
    /// 「正在运行 N 个智能体」 is a live status, not a finished count, and the
    /// row read as done without the sweep. The row keeps its own icon — the
    /// live dots stay on the working row.
    var hasRunningBackgroundAgent: Bool { summary.activeAgentCount > 0 }

    /// Whether the group's whole running work is dispatched subagents
    /// (pp 2026-11-21, rule A).
    ///
    /// Such a row is the subagent's row, not the main turn's working row: when
    /// a newer row owns the working mark it settles into the subagent form —
    /// its own icon, 「正在运行 N 个智能体」 and the activity sweep — so the
    /// three-dot mark stays on the live tail alone. A control call
    /// (`send_input` / `wait` / `close`) or a running thinking block is the
    /// main agent's own work and never takes this branch.
    var settlesAsRunningSubagentRow: Bool {
        let running = steps.filter { $0.isRunning }
        guard !running.isEmpty else { return false }
        return running.allSatisfy { step in
            guard let call = step.toolCall else { return false }
            return call.kind == .task && TimelineTurnActions.isDispatchAgentCall(call.item)
        }
    }

    /// Whether the chat profile's live mark may seat on this group while a turn
    /// is active, when the runtime does not report the turn itself
    /// (pp 2026-11-10).
    ///
    /// A group whose steps ended in a terminal failure is residue from an
    /// interrupted turn, not the live one. The adapter used to select the last
    /// step group whenever a send was in flight, so the moment the user tapped
    /// send the interrupted row was drawn with the running mark again and only
    /// settled once the new turn's rows arrived. A group with a running step
    /// always qualifies, including the between-steps gap where every step is
    /// done; only a terminal failure with nothing running disqualifies it.
    var canCarryLiveMark: Bool {
        isRunning || !hasTerminalFailure
    }

    var hasTerminalFailure: Bool {
        steps.contains {
            [.failed, .cancelled, .interrupted].contains($0.status)
        }
    }

    /// The live mark's full rule (pp 2026-11-10, ⚠️ follow-up the same day).
    ///
    /// The runtime's own turn state wins: while the turn really runs, a failed
    /// tool inside the group is just a failed tool — the agent moved on and
    /// the row must keep the live pose through the next gap, otherwise a
    /// mid-turn ⚠️ settles the row while the turn still runs. Only a stopped
    /// turn (`turnIsRunning == false`) falls back to the residue rule.
    ///
    /// Callers must pass "streaming", not the raw in-flight status: inside an
    /// accepted stop's optimistic idle the runtime is still reported as
    /// running, yet the turn is over and an interrupted group must not regain
    /// the mark (pp 2026-11-14).
    func canCarryLiveMark(turnIsRunning: Bool) -> Bool {
        // An interrupted group is residue, never the live turn. Without this
        // guard a new turn's stream start re-seats the mark on the previous
        // (stopped) group until the new turn's own first row arrives — the
        // queued-send flash (device 2026-11-14). The mid-turn failure case
        // carries no `turnInterrupted` marker, so it still falls through.
        guard !hasInterruptedStep else { return false }
        return turnIsRunning || canCarryLiveMark
    }

    /// The settled row's failure icon: only a genuinely failed step draws it
    /// (pp 2026-11-14 decided the interrupt cause does not need its own glyph;
    /// a stopped tool already lands as `failed`).
    var hasFailure: Bool {
        steps.contains {
            if case .failed = $0.status { return true }
            return false
        }
    }

    /// Whether the row may draw the live pose. A step that still reports
    /// `running` is stale whenever fresh live facts say the turn stopped
    /// (idle, or an accepted stop's optimistic idle); only a truly streaming
    /// turn may animate it. This is the stop-tap half of the 2026-11-14 fix:
    /// the stop ack proves the turn is over even while row snapshots lag.
    ///
    /// Rule A (pp 2026-11-21): the working mark belongs to the live tail. Once
    /// the main turn has moved past a group whose dispatched subagent is still
    /// working, the row settles into the subagent form (icon + sweep) — the
    /// three dots must not appear on two rows at once.
    ///
    /// The rule only applies when a **newer** row owns the mark. If this
    /// group is still the newest row that would draw one (body text streams
    /// after it, or the newer groups have nothing running), it keeps the
    /// dots: the standalone 「正在处理中」 row is suppressed while the turn
    /// has step groups, so settling it here would leave the screen with no
    /// working mark at all (pp 2026-11-21: 工作行调用子代理时三个点不能消失).
    func showsRunningPose(isLiveTail: Bool,
                          isMarkOwner: Bool,
                          allowsRunningPose: Bool) -> Bool {
        if isLiveTail { return true }
        if settlesAsRunningSubagentRow, !isMarkOwner { return false }
        return isRunning && allowsRunningPose
    }

    /// The step the live row shows: the trailing-most running step, else the
    /// last one (the official running branch reads `items.last`).
    ///
    /// A dispatched subagent stays `running` for its whole lifetime. Once the
    /// main turn has newer steps, it must not win this rule — otherwise every
    /// gap between the main agent's own tools falls back to
    /// 「正在运行智能体 X」 while the subagent works in the background
    /// (pp 2026-11-21). It still owns the row when it is the trailing step.
    var liveStep: TimelineStep? {
        steps.last(where: { step in
            guard step.isRunning else { return false }
            guard let call = step.toolCall else { return true }
            return !(call.kind == .task && TimelineTurnActions.isDispatchAgentCall(call.item))
        }) ?? steps.last
    }

    var toolCalls: [CodeToolCall] { steps.compactMap(\.toolCall) }

    var thinkingCount: Int {
        steps.reduce(0) { $0 + ($1.thinkingText == nil ? 0 : 1) }
    }
}

/// The settled row's counts: 「思考 N 次 · 询问 X 次 · 读取 Y 个文件 ·
/// 运行 Z 个命令 · 编辑 W 个文件」 (pp 2026-10-29, 询问 pp 2026-11-16).
/// File categories count distinct targets, the same rule `CodeToolLabelPlan`
/// uses for its summary phrases; questions count calls — every question is
/// its own interaction. A question used to fall through the summarizer's
/// `default`, so a step group holding 2 thinking + 1 question titled itself
/// 「思考 2 次」 while the sheet listed three rows (pp 2026-11-16).
nonisolated struct TimelineStepSummary: Hashable {
    var thinkingCount = 0
    var askedCount = 0
    /// Subagent (`task`) calls. They get their own phrase because the generic
    /// tool phrases do not cover them: without it a group of one thinking step
    /// plus one subagent run read as 「思考 1 次」 and nothing else
    /// (pp 2026-11-18).
    var agentCount = 0
    /// The dispatch calls among them that are still running. The phrase turns
    /// present-tense while any is live: 「正在运行 N 个智能体」 — a subagent
    /// working in the background is not a finished count (pp 2026-11-18).
    var activeAgentCount = 0
    var readFiles = 0
    var ranCommands = 0
    var editedFiles = 0
    var toolCount = 0

    var isEmpty: Bool {
        thinkingCount == 0 && askedCount == 0 && agentCount == 0 && readFiles == 0
            && ranCommands == 0 && editedFiles == 0 && toolCount == 0
    }
}

nonisolated enum TimelineStepSummarizer {
    static func summary(steps: [TimelineStep], cwd: String?) -> TimelineStepSummary {
        var summary = TimelineStepSummary()
        var read: Set<String> = []
        var ran: Set<String> = []
        var edited: Set<String> = []
        for step in steps {
            if step.thinkingText != nil {
                summary.thinkingCount += 1
                continue
            }
            guard let call = step.toolCall else { continue }
            summary.toolCount += 1
            // A question is its own category. `CodeToolLabelPlan.make` folds
            // it into the generic `other/.tools` phrase, so the verb switch
            // below can never see it — read the call's kind directly.
            if call.kind == .question {
                summary.askedCount += 1
                continue
            }
            // A subagent call is its own phrase: `CodeToolLabelPlan` folds it
            // into `.ranAgent`, which the verb switch below never matches, so
            // without this branch the row would not mention it at all.
            if call.kind == .task {
                summary.agentCount += 1
                if step.isRunning, TimelineTurnActions.isDispatchAgentCall(call.item) {
                    summary.activeAgentCount += 1
                }
                continue
            }
            guard let plan = CodeToolLabelPlan.make(calls: [call], cwd: cwd),
                  let verb = plan.verb else { continue }
            let target = plan.target ?? call.id
            switch verb {
            case .read: read.insert(target)
            case .ran: ran.insert(target)
            case .edited, .created, .updated: edited.insert(target)
            default: break
            }
        }
        summary.readFiles = read.count
        summary.ranCommands = ran.count
        summary.editedFiles = edited.count
        return summary
    }
}

/// The settled row's one-line text: 「思考 N 次 · 询问 X 次 · 运行了 A 个智能体 ·
/// 读取 Y 个文件 · 运行 Z 个命令 · 编辑 W 个文件」. While a dispatched agent is
/// still running the agent phrase turns present-tense (「正在运行 N 个智能体」),
/// so a background subagent never reads as finished (pp 2026-11-18). Kept next
/// to the counts so the row, the detail title and the gate cannot drift.
nonisolated enum TimelineStepSummaryText {
    static func line(_ summary: TimelineStepSummary,
                     locale: Locale = .autoupdatingCurrent) -> String {
        var parts: [String] = []
        if summary.thinkingCount > 0 {
            parts.append(String(localized: "思考 \(summary.thinkingCount) 次", locale: locale))
        }
        if summary.askedCount > 0 {
            parts.append(String(localized: "询问 \(summary.askedCount) 次", locale: locale))
        }
        if summary.agentCount > 0 {
            parts.append(agentPhrase(count: summary.agentCount,
                                     active: summary.activeAgentCount,
                                     locale: locale))
        }
        if summary.readFiles > 0 {
            parts.append(String(localized: "读取 \(summary.readFiles) 个文件", locale: locale))
        }
        if summary.ranCommands > 0 {
            parts.append(String(localized: "运行 \(summary.ranCommands) 个命令", locale: locale))
        }
        if summary.editedFiles > 0 {
            parts.append(String(localized: "编辑 \(summary.editedFiles) 个文件", locale: locale))
        }
        if parts.isEmpty, summary.toolCount > 0 {
            parts.append(String(localized: "工具调用 \(summary.toolCount) 次", locale: locale))
        }
        if parts.isEmpty {
            parts.append(String(localized: "thought_process", locale: locale))
        }
        return parts.joined(separator: " · ")
    }

    /// 「正在运行 N 个智能体」 while a dispatch is still running — a subagent
    /// working in the background is not a finished count (pp 2026-11-18,
    /// 文案改进行时) — else 「运行了 N 个智能体」, the wording the merged
    /// row's official `ccr_summary_task_*` pairs use. Inline like the rest of
    /// this line (「思考 N 次」…), so the phrase reads the same in every
    /// locale the function falls back to.
    private static func agentPhrase(count: Int, active: Int, locale: Locale) -> String {
        guard active > 0 else {
            return String(localized: "运行了 \(count) 个智能体", locale: locale)
        }
        return String(localized: "正在运行 \(active) 个智能体", locale: locale)
    }
}

/// One ordered element the chat profile's timeline renders as a top-level row.
nonisolated enum TimelineChatUnit: Identifiable, Equatable {
    case stepGroup(TimelineStepGroup, rowIDs: [String])
    case message(key: String, rowIDs: [String])
    case standalone(rowID: String)

    var id: String {
        switch self {
        case let .stepGroup(group, _): return group.id
        case let .message(key, _): return key
        case let .standalone(rowID): return rowID
        }
    }

    /// The wire rows this unit renders, in wire order.
    var rowIDs: [String] {
        switch self {
        case let .stepGroup(_, rowIDs): return rowIDs
        case let .message(_, rowIDs): return rowIDs
        case let .standalone(rowID): return [rowID]
        }
    }
}

/// Splits the wire rows into the chat profile's ordered units.
///
/// Rules (the chat profile is chronological by design; it never merges across
/// messages the way the Code planner does):
/// - consecutive reasoning/tool rows form one step group, broken by body text,
///   a user message, a declared turn change, or any other row;
/// - consecutive body rows sharing a message key form one message group
///   (the key is the Code planner's `groupKey`, so live and history agree);
/// - an interaction target keeps its own standalone row;
/// - sub-agent child rows stay out of the main timeline (L2.1).
nonisolated enum TimelineChatGrouping {
    /// `excludesSubAgentChildren` is the main timeline's L2.1 rule. The
    /// SubAgent panel renders exactly those child rows, so it groups with the
    /// flag off; every other caller keeps the default.
    /// - Parameter startingTurnID: the declared turn in effect before the
    ///   first item. The pass carries that cursor across rows, so a caller
    ///   grouping a suffix of a longer timeline must seed it: otherwise the
    ///   first `turnId` in the suffix looks like no change and a step group or
    ///   message that the full pass would close at that row stays merged.
    /// - Parameter standaloneTargets: the interaction targets that still need
    ///   a row of their own. A session-blocking card (approvals, questions) is
    ///   drawn in the composer dock, so its row can merge into the running step
    ///   group like any other step; only a non-blocking (inline) card needs the
    ///   standalone row to live under (pp 2026-11-16). Defaults to
    ///   `interactionTargets` to keep the older one-set callers unchanged.
    /// - Parameter splitsOnTurnChange: whether a declared `turnId` change
    ///   closes the open step run / message. The main timeline keeps it on.
    ///   The SubAgent panel turns it off: one card is one dispatched run, and
    ///   the connector can stamp a child row with the main session's newer
    ///   turn when the user sends while the sub-agent runs (pp 2026-12-04,
    ///   prod: card fc1db8999400 rows 2723/2724 carried the main turn
    ///   `…3064ca27` between `…8758dd0` neighbours, so one run drew as three
    ///   step groups, subagent.units why=turn×2). With it off a change of
    ///   `content.parentItemId` closes the run instead: a resumed task's rows
    ///   hang off its SendMessage call, so the dispatch run and the resumed
    ///   run stay two groups in the panel's merged lineage.
    static func units(items: [V2TimelineItem],
                      profile: CodeRuntimeProfile,
                      interactionTargets: Set<String>,
                      standaloneTargets: Set<String>? = nil,
                      cwd: String? = nil,
                      startingTurnID: V2TurnID? = nil,
                      excludesSubAgentChildren: Bool = true,
                      splitsOnTurnChange: Bool = true) -> [TimelineChatUnit] {
        var units: [TimelineChatUnit] = []
        var stepItems: [V2TimelineItem] = []
        var messageKey: String?
        var messageRows: [V2TimelineItem] = []
        var consumed: Set<String> = []
        var currentTurnID: V2TurnID? = startingTurnID
        var currentParentID: String?
        let standalone = standaloneTargets ?? interactionTargets

        func flushSteps() {
            guard !stepItems.isEmpty else { return }
            let steps = stepItems.map { step(for: $0, profile: profile) }
            let firstID = stepItems.first.map(spanID) ?? steps.first?.id ?? "steps"
            units.append(.stepGroup(
                TimelineStepGroup(
                    id: "steps:\(firstID)", steps: steps,
                    summary: TimelineStepSummarizer.summary(steps: steps, cwd: cwd),
                    hasInterruptedStep: stepItems.contains {
                        $0.raw["content"]?["turnInterrupted"]?.boolValue == true
                    }),
                rowIDs: stepItems.map(\.id)))
            stepItems.removeAll()
        }

        func flushMessage() {
            guard let key = messageKey, !messageRows.isEmpty else {
                messageKey = nil
                messageRows.removeAll()
                return
            }
            units.append(.message(key: key, rowIDs: messageRows.map(\.id)))
            messageKey = nil
            messageRows.removeAll()
        }

        func flushAll() {
            flushSteps()
            flushMessage()
        }

        let ordered = items.sorted(by: wireOrder)
        for (index, item) in ordered.enumerated() {
            guard consumed.insert(item.id).inserted else { continue }
            if excludesSubAgentChildren, isSubAgentChild(item) { continue }
            if standalone.contains(item.id) {
                flushAll()
                units.append(.standalone(rowID: item.id))
                continue
            }
            if !splitsOnTurnChange,
               let parent = TimelineText.first(item.raw["content"]?["parentItemId"]) {
                if let currentParentID, currentParentID != parent { flushAll() }
                currentParentID = parent
            }
            if splitsOnTurnChange, let declared = item.turnId {
                // An Agent card joins the step run it was dispatched from even
                // when its own row declares another turn: the card is
                // published by its own fold and can keep a turn id the message
                // rows around it never carried (pp 2026-11-18: every neighbour
                // in one turn, the card alone in another, and the run split
                // into three one-line rows with the footer bucket split too).
                // Only a card whose run really ends here — the next declaring
                // row names a different turn — is a boundary. The card is a
                // standalone card by product design, so it never opens a step
                // run of its own.
                let nextDeclared = ordered[(index + 1)...].lazy
                    .compactMap { $0.turnId }.first
                let cardJoinsTheRun = SubAgentProgress.isAgentCall(item)
                    && currentTurnID != nil && nextDeclared == currentTurnID
                if !cardJoinsTheRun {
                    if let currentTurnID, currentTurnID != declared { flushAll() }
                    currentTurnID = declared
                }
            }

            if isReasoning(item) || isToolRow(item) {
                // An answered AskUserQuestion leaves the step run and draws
                // the official answered card in its own row (pp 2026-11-20).
                // Pending questions stay in the run as the 询问 step.
                if isToolRow(item),
                   CodeToolCall.wireName(for: item) == "AskUserQuestion",
                   QuestionAnsweredModel(item: item) != nil {
                    flushAll()
                    units.append(.standalone(rowID: item.id))
                    continue
                }
                flushMessage()
                stepItems.append(item)
                continue
            }

            if item.type == .message {
                flushSteps()
                if item.role == .user { flushMessage() }
                let key = CodeMessageBuilder.groupKey(for: item) ?? item.id
                if key != messageKey {
                    flushMessage()
                    messageKey = key
                }
                messageRows.append(item)
                continue
            }

            flushAll()
            units.append(.standalone(rowID: item.id))
        }

        flushAll()
        return units
    }

    private static func step(for item: V2TimelineItem,
                             profile: CodeRuntimeProfile) -> TimelineStep {
        if isReasoning(item) {
            return .thinking(id: item.id, text: item.displayText, status: item.status)
        }
        let call = CodeToolCall(
            item: item,
            kind: profile.kind(for: CodeToolCall.wireName(for: item),
                               wireKind: CodeToolCall.wireKind(for: item)))
        return .tool(call: call)
    }

    /// The group's stable address: the first step's declared item id when the
    /// connector provides one, else its row id (the Code planner's span rule).
    private static func spanID(for item: V2TimelineItem) -> String {
        TimelineText.first(item.source["itemId"]) ?? item.id
    }

    private static func isReasoning(_ item: V2TimelineItem) -> Bool {
        item.type == .reasoning
            || (item.type == .system && item.raw["content"]?["kind"] == .string("reasoning"))
    }

    private static func isToolRow(_ item: V2TimelineItem) -> Bool {
        item.type == .tool || item.type == .fileChange
            || item.raw["content"]?["kind"] == .string("file_change")
    }

    /// A row the grouping folds into a step run (reasoning or tool).
    static func isStepRow(_ item: V2TimelineItem) -> Bool {
        isReasoning(item) || isToolRow(item)
    }

    static func isSubAgentChildRow(_ item: V2TimelineItem) -> Bool { isSubAgentChild(item) }

    private static func isSubAgentChild(_ item: V2TimelineItem) -> Bool {
        TimelineText.first(item.raw["content"]?["parentItemId"]) != nil
    }

    /// The `currentTurnID` the pass carries into `sortedItems[index]`.
    ///
    /// Mirrors the pass's skip order exactly: sub-agent children and
    /// interaction targets `continue` before the turn block, so their
    /// `turnId` never updates the cursor. Callers must guarantee unique ids
    /// (the cache rebuilds on duplicates), otherwise the skipped duplicate
    /// would need the same treatment as `consumed`.
    static func turnContext(before index: Int,
                            in sortedItems: [V2TimelineItem],
                            interactionTargets: Set<String>) -> V2TurnID? {
        var probe = index - 1
        while probe >= 0 {
            let item = sortedItems[probe]
            probe -= 1
            if isSubAgentChild(item) { continue }
            if interactionTargets.contains(item.id) { continue }
            if let declared = item.turnId { return declared }
        }
        return nil
    }

    static func wireOrder(_ lhs: V2TimelineItem, _ rhs: V2TimelineItem) -> Bool {
        lhs.orderSeq == rhs.orderSeq ? lhs.id < rhs.id : lhs.orderSeq < rhs.orderSeq
    }
}
