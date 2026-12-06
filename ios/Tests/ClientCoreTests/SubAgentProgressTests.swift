import Foundation
import Testing
@testable import ClientCore

/// L2 iOS batch (claude-subagent-progress-tasks.md §3.2/§3.3): capsule state,
/// phase words, number formats, panel tabs/children and the widened grouping.
@Suite struct SubAgentProgressTests {
    private func item(_ id: String, type: String = "tool", status: String = "running", order: Int = 1,
                      role: String? = nil, createdAt: String? = nil, updatedAt: String? = nil,
                      source: [String: Any]? = nil,
                      content: [String: Any]) throws -> V2TimelineItem {
        var value = try itemObject(id: id, order: order)
        value["type"] = type; value["status"] = status; value["content"] = content
        if let role { value["role"] = role }
        if let createdAt { value["createdAt"] = createdAt }
        if let updatedAt { value["updatedAt"] = updatedAt }
        if let source { value["source"] = source }
        return try decode(value)
    }

    private func cardItem(_ id: String = "card", order: Int = 1, status: String = "running",
                          description: String? = "排查服务状态", agentType: String? = nil,
                          prompt: String? = nil, agents: [String: Any]? = nil, usage: [String: Any]? = nil,
                          summary: String? = nil, agentId: String? = nil, parentItemId: String? = nil,
                          createdAt: String? = nil, updatedAt: String? = nil, endTime: Int? = nil) throws -> V2TimelineItem {
        var content: [String: Any] = ["kind": "agent_call", "action": "invoke"]
        if let description { content["description"] = description }
        if let agentType { content["agentType"] = agentType }
        if let prompt { content["prompt"] = prompt }
        if let agents { content["agents"] = agents }
        if let usage { content["usage"] = usage }
        if let summary { content["summary"] = summary }
        if let agentId { content["agentId"] = agentId }
        if let parentItemId { content["parentItemId"] = parentItemId }
        if let endTime { content["endTime"] = endTime }
        return try item(id, status: status, order: order, createdAt: createdAt, updatedAt: updatedAt, content: content)
    }

    /// The epoch-ms `endTime` the connector folds onto a terminal card.
    private func millis(_ iso: String) -> Int {
        let formatter = ISO8601DateFormatter()
        return Int(formatter.date(from: iso)!.timeIntervalSince1970 * 1000)
    }

    private func card(_ item: V2TimelineItem) throws -> SubAgentCard {
        try #require(SubAgentProgress.card(item))
    }

    /// The connector's launch receipt: the subagent is dispatched but has not
    /// reported a task event yet, so this entry is still `async_launched`.
    private func asyncEntry(_ status: String = "async_launched") -> [String: Any] {
        ["t1": ["status": status, "subagentType": "general-purpose"]]
    }

    // MARK: Card projection

    @Test func cardParsingReadsTheConnectorConvention() throws {
        let parsed = try card(try cardItem(description: "分析日志", agentType: "Explore", prompt: "Check the logs",
            agents: ["t1": ["status": "running", "lastToolName": "Bash", "subagentType": "Explore"]],
            usage: ["toolCalls": 7, "tokens": 33_555, "durationMs": 24_723],
            summary: "AUDIT DONE", agentId: "t1"))
        #expect(parsed.id == "card")
        #expect(parsed.taskName == "分析日志")
        #expect(parsed.agentType == "Explore")
        #expect(parsed.badge == "Explore")
        #expect(parsed.prompt == "Check the logs")
        #expect(parsed.phase == .running)
        #expect(parsed.toolCalls == 7 && parsed.tokens == 33_555 && parsed.durationMs == 24_723)
        #expect(parsed.summary == "AUDIT DONE")
        #expect(parsed.isTopLevel)
        // Default type names earn no badge; the task name falls back to Agent.
        let plain = try card(try cardItem(description: nil, agentType: "general-purpose"))
        #expect(plain.badge == nil && plain.agentType == "general-purpose")
        #expect(plain.taskName == String(localized: "Agent"))
        // Non-card items never project.
        #expect(SubAgentProgress.card(try item("tool", content: ["kind": "command", "command": "ls"])) == nil)
        #expect(SubAgentProgress.card(try item("text", type: "message", content: ["text": "hi"])) == nil)
    }

    @Test func nestedCardsCarryTheirParentAndTheEntryPointFiltersThem() throws {
        let outer = try cardItem("outer", order: 1)
        let nested = try cardItem("nested", order: 2, parentItemId: "outer")
        #expect(SubAgentProgress.topLevelCards(in: [outer, nested]).map(\.id) == ["outer"])
        #expect(SubAgentProgress.cards(in: [outer, nested]).map(\.id) == ["outer", "nested"])
        #expect(try card(nested).parentItemID == "outer")
        #expect(try !card(nested).isTopLevel)
    }

    @Test func phaseWordsAreDefensive() throws {
        func phase(_ status: String) throws -> SubAgentPhase { try card(try cardItem(status: status)).phase }
        #expect(try phase("running") == .running)
        #expect(try phase("pending") == .running)
        #expect(try phase("done") == .completed)
        #expect(try phase("failed") == .failed)
        #expect(try phase("interrupted") == .interrupted)
        #expect(try phase("cancelled") == .interrupted)
        #expect(try phase("running").word == "运行中")
        #expect(try phase("done").word == "已完成")
        #expect(try phase("failed").word == "失败")
        #expect(try phase("interrupted").word == "已中断")
        // An unrecognized wire status travels verbatim (未知原文).
        let custom = try phase("vendor_paused")
        #expect(custom == .unknown("vendor_paused") && custom.word == "vendor_paused")
        // A missing status has nothing to pass through.
        var value = try itemObject(id: "card", order: 1)
        value["type"] = "tool"; value["content"] = ["kind": "agent_call"]
        value.removeValue(forKey: "status")
        let missing = try card(try decode(value))
        #expect(missing.phase == .unknown(nil) && missing.phase.word == "未知")
        // 启动中 is a word of its own — it must not borrow 运行中's.
        let starting = try card(try cardItem(status: "running", agents: asyncEntry()))
        #expect(starting.phase == .starting && starting.phase.word == "启动中")
    }

    // MARK: Launch window (async_launched)
    //
    // The item status and the agents entry disagree on purpose: a launch
    // receipt keeps the entry at `async_launched` while the item is already
    // `running`, and an old connector may even stamp `done` on it. The entry
    // is the only thing that knows, so it outranks the item status.

    @Test func doneWithAsyncAgentEntryDefendsToStarting() throws {
        // The false-done window: the item is terminal, the subagent is not.
        let stale = try card(try cardItem(status: "done", agents: asyncEntry()))
        #expect(stale.phase == .starting && stale.phase.word == "启动中")
        // Mid-launch the item already reads "running" — 启动中 must win over it.
        let launching = try card(try cardItem(status: "running", agents: asyncEntry()))
        #expect(launching.phase == .starting)
        // …and over "pending" / "waiting_approval" too.
        #expect(try card(try cardItem(status: "pending", agents: asyncEntry())).phase == .starting)
        // Failures stay failures: a launch never launders a real failure.
        #expect(try card(try cardItem(status: "failed", agents: asyncEntry())).phase == .failed)
        #expect(try card(try cardItem(status: "interrupted", agents: asyncEntry())).phase == .interrupted)
    }

    @Test func doneWithoutAsyncAgentEntryStaysCompleted() throws {
        // No agents entry at all: the pre-existing mapping, untouched.
        #expect(try card(try cardItem(status: "done")).phase == .completed)
        // A finished subagent says so on its entry: no launch signal to honor.
        let finished = try card(try cardItem(status: "done", agents: asyncEntry("completed")))
        #expect(finished.phase == .completed && finished.phase.word == "已完成")
        // An entry without a status is not a launch (缺失不显), or every card
        // with an agents map would be stuck at 启动中 forever.
        let bare = try card(try cardItem(status: "done", agents: ["t1": ["subagentType": "Explore"]]))
        #expect(bare.phase == .completed)
        // Only the single-entry map launches: with several tasks the primary
        // entry is the one that reports a real state.
        let multi = try card(try cardItem(status: "running",
            agents: ["t1": ["status": "async_launched"], "t2": ["status": "running"]]))
        #expect(multi.phase == .running)
    }

    @Test func startingIsActiveAndKeepsTheCapsuleAndDefaultTab() throws {
        let starting = try cardItem("a", order: 1, description: "排查日志", agents: asyncEntry())
        let state = SubAgentProgress.capsuleState([starting, try cardItem("b", order: 2, status: "done")])
        #expect(state.isVisible && state.runningCount == 1)
        #expect(state.latestRunningID == "a" && state.title == "1 个智能体正在运行")
        // VoiceOver follows the phase word instead of a hardcoded 运行中.
        #expect(state.accessibilityText == "1 个智能体正在运行，启动中")
        let running = SubAgentProgress.capsuleState([try cardItem("a", order: 1, description: "排查日志")])
        #expect(running.accessibilityText == "1 个智能体正在运行，运行中")
        // …and a failing batch still overrides both.
        let failed = SubAgentProgress.capsuleState(try [
            cardItem("x", order: 1, status: "failed", agents: asyncEntry("failed")),
            cardItem("y", order: 2, agents: asyncEntry())])
        #expect(failed.hasFailure && failed.accessibilityText.hasSuffix("，失败"))
    }

    @Test func startingIsNotAFailure() throws {
        let parsed = try card(try cardItem(status: "done", agents: asyncEntry()))
        #expect(!parsed.phase.isFailure)
        // A fresh dispatch clears an older batch's failure like any other.
        let failed = try cardItem("old", order: 1, status: "failed",
                                  createdAt: "2026-10-05T10:00:00Z", endTime: millis("2026-10-05T10:05:00Z"))
        let fresh = try cardItem("new", order: 2, agents: asyncEntry(), createdAt: "2026-10-05T10:10:00Z")
        let state = SubAgentProgress.capsuleState([failed, fresh])
        #expect(state.isVisible && !state.hasFailure)
    }

    @Test func startingHidesTheFinalOutputSection() throws {
        // The panel shows 最终输出 only when `!phase.isActive`; a launching card
        // that already carries a summary (a folded early receipt) must not
        // pass that gate while the subagent is still launching.
        let launching = try card(try cardItem(status: "done", agents: asyncEntry(), summary: "EARLY DRAFT"))
        #expect(launching.phase.isActive && launching.summary == "EARLY DRAFT")
        // The same card once the entry reports a real state closes normally.
        let closed = try card(try cardItem(status: "done", agents: asyncEntry("completed"), summary: "FINAL"))
        #expect(!closed.phase.isActive)
    }

    @Test func unknownStatusStillPassesThrough() throws {
        // The launch signal never invents a phase for an unrecognized status:
        // 防御式透传 keeps the wire text verbatim.
        let custom = try card(try cardItem(status: "vendor_paused", agents: asyncEntry()))
        #expect(custom.phase == .unknown("vendor_paused") && custom.phase.word == "vendor_paused")
        // …and a launching card is not active, so it cannot hold the capsule.
        #expect(!custom.phase.isActive)
        // The item status is the passthrough source; the entry is the fallback.
        var value = try itemObject(id: "card", order: 1)
        value["type"] = "tool"
        value.removeValue(forKey: "status")
        value["content"] = ["kind": "agent_call", "agents": ["t1": ["status": "vendor_paused"]]]
        let fallback = try card(try decode(value))
        #expect(fallback.phase == .unknown("vendor_paused"))
    }

    // MARK: Capsule

    @Test func capsuleAlwaysShowsTheRunningAgentCount() throws {
        let first = try cardItem("a", order: 1, description: "排查系统资源")
        let second = try cardItem("b", order: 2, description: "排查进程")
        let single = SubAgentProgress.capsuleState([first])
        #expect(single.isVisible && single.runningCount == 1)
        #expect(single.title == "1 个智能体正在运行")
        #expect(single.latestRunningID == "a")
        let pair = SubAgentProgress.capsuleState([first, second])
        #expect(pair.title == "2 个智能体正在运行")
        // All-terminal cards leave no capsule.
        let done = SubAgentProgress.capsuleState([try cardItem("done", status: "done")])
        #expect(!done.isVisible && done.latestRunningID == nil)
        // The newest running card is the capsule's default chip in the flat panel.
        let mixed = SubAgentProgress.capsuleState([try cardItem("old", order: 1, status: "done"),
                                                   try cardItem("new", order: 2)])
        #expect(mixed.latestRunningID == "new" && mixed.runningCount == 1)
    }

    @Test func capsuleListLiveTextFollowsTheNewestVisibleRow() throws {
        // Keep the helpers' names free: `cardItem`/`card` are local helpers.
        let runningItem = try cardItem(description: "Sleep five minutes then report")
        let runningCard = try card(runningItem)
        // A running command reads like the reference: the tool's own name.
        let command = try item("t1", type: "tool", status: "running", order: 2,
                               content: ["kind": "command", "toolName": "Bash",
                                         "command": "sleep 300", "parentItemId": "card"])
        #expect(SubAgentProgress.liveActivityText(for: runningCard, in: [runningItem, command]) == "正在运行 Bash 指令")
        // A tool without a wire name keeps its row title, which is already a verb.
        let bareTool = try item("t2", type: "tool", status: "running", order: 2,
                                content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        #expect(SubAgentProgress.liveActivityText(for: runningCard, in: [runningItem, bareTool]) == "执行 ls")
        // Reasoning and a streaming reply use their own words.
        let reasoning = try item("r1", type: "reasoning", status: "running", order: 3,
                                 content: ["kind": "reasoning", "text": "hmm", "parentItemId": "card"])
        #expect(SubAgentProgress.liveActivityText(for: runningCard, in: [runningItem, reasoning]) == "正在思考")
        let reply = try item("m1", type: "message", status: "running", order: 4, role: "assistant",
                             content: ["text": "working", "parentItemId": "card"])
        #expect(SubAgentProgress.liveActivityText(for: runningCard, in: [runningItem, reply]) == "正在回复")
        // Before the first row arrives the phase word stands in; a settled card
        // never shows a live line.
        #expect(SubAgentProgress.liveActivityText(for: runningCard, in: [runningItem]) == "运行中")
        let finishedItem = try cardItem("done", status: "done")
        #expect(SubAgentProgress.liveActivityText(for: try card(finishedItem), in: [finishedItem]) == "已完成")
    }

    @Test func capsuleTurnsRedWhileAnySubAgentFailed() throws {
        let normal = SubAgentProgress.capsuleState(try [cardItem("a", order: 1), cardItem("b", order: 2, status: "done")])
        #expect(!normal.hasFailure)
        let failed = SubAgentProgress.capsuleState(try [cardItem("a", order: 1, status: "failed"), cardItem("b", order: 2)])
        #expect(failed.hasFailure && failed.isVisible)
        let interrupted = SubAgentProgress.capsuleState(try [cardItem("a", order: 1, status: "interrupted"), cardItem("b", order: 2)])
        #expect(interrupted.hasFailure)
        // Nested cards stay inside the parent's panel: they neither run the
        // capsule nor tint it.
        let nestedOnly = SubAgentProgress.capsuleState(try [cardItem("a", order: 1, status: "failed", parentItemId: "outer")])
        #expect(!nestedOnly.isVisible && !nestedOnly.hasFailure)
    }

    // MARK: Capsule failure scope (pp 2026-10-03, option A: newest batch only)

    @Test func capsuleClearsOlderFailuresOnceANewSubAgentIsDispatched() throws {
        let failed = try cardItem("old", order: 1, status: "failed",
                                  createdAt: "2026-10-03T10:00:00Z", endTime: millis("2026-10-03T10:05:00Z"))
        let fresh = try cardItem("new", order: 2, createdAt: "2026-10-03T10:10:00Z")
        let state = SubAgentProgress.capsuleState([failed, fresh])
        #expect(state.isVisible && !state.hasFailure)
    }

    @Test func capsuleStaysRedForAFreshBatchFailure() throws {
        let stale = try cardItem("stale", order: 1, status: "failed",
                                 createdAt: "2026-10-03T09:00:00Z", endTime: millis("2026-10-03T09:05:00Z"))
        let failed = try cardItem("failed", order: 2, status: "failed",
                                  createdAt: "2026-10-03T10:00:00Z", endTime: millis("2026-10-03T10:05:00Z"))
        let running = try cardItem("running", order: 3, createdAt: "2026-10-03T10:00:00Z")
        let state = SubAgentProgress.capsuleState([stale, failed, running])
        #expect(state.isVisible && state.hasFailure)
    }

    @Test func capsuleKeepsRedForAParallelFailureOfTheRunningBatch() throws {
        // Dispatched together: the failure ends while its sibling still runs
        // and nothing newer was dispatched, so the capsule stays red.
        let failed = try cardItem("failed", order: 1, status: "failed",
                                  createdAt: "2026-10-03T10:00:00Z", endTime: millis("2026-10-03T10:05:00Z"))
        let running = try cardItem("running", order: 2, createdAt: "2026-10-03T10:00:00Z")
        #expect(SubAgentProgress.capsuleState([failed, running]).hasFailure)
    }

    @Test func capsuleFailureWithoutTimingStaysRed() throws {
        // No parseable dispatch or end time anywhere: the failure must not be
        // silently swallowed just because the clock is missing.
        let failed = try cardItem("failed", order: 1, status: "failed", createdAt: "", updatedAt: "")
        let running = try cardItem("running", order: 2)
        #expect(SubAgentProgress.capsuleState([failed, running]).hasFailure)
    }

    // MARK: Formats

    @Test func tokenAndDurationFormatsFollowTheDesignRanges() {
        #expect(SubAgentUsageFormat.tokens(0) == "0")
        #expect(SubAgentUsageFormat.tokens(999) == "999")
        #expect(SubAgentUsageFormat.tokens(1_000) == "1k")
        #expect(SubAgentUsageFormat.tokens(31_200) == "31.2k")
        #expect(SubAgentUsageFormat.tokens(33_555) == "33.6k")
        #expect(SubAgentUsageFormat.tokens(999_999) == "1M")
        #expect(SubAgentUsageFormat.tokens(1_000_000) == "1M")
        #expect(SubAgentUsageFormat.tokens(1_200_000) == "1.2M")
        #expect(SubAgentUsageFormat.duration(milliseconds: 400) == "0.4 秒")
        #expect(SubAgentUsageFormat.duration(milliseconds: 4_858) == "4.9 秒")
        #expect(SubAgentUsageFormat.duration(milliseconds: 6_000) == "6 秒")
        #expect(SubAgentUsageFormat.duration(milliseconds: 60_000) == "1 分钟")
        #expect(SubAgentUsageFormat.duration(milliseconds: 90_000) == "1.5 分钟")
        #expect(SubAgentUsageFormat.duration(milliseconds: 120_000) == "2 分钟")
        // The visible strip uses clock notation beside the clock glyph.
        #expect(SubAgentUsageFormat.clock(milliseconds: 400) == "0:00")
        #expect(SubAgentUsageFormat.clock(milliseconds: 4_858) == "0:04")
        #expect(SubAgentUsageFormat.clock(milliseconds: 60_000) == "1:00")
        #expect(SubAgentUsageFormat.clock(milliseconds: 90_000) == "1:30")
        #expect(SubAgentUsageFormat.clock(milliseconds: 2_268_000) == "37:48")
        #expect(SubAgentUsageFormat.clock(milliseconds: 3_723_000) == "1:02:03")
    }

    @Test func metricsStripUsesGlyphsAndClockTime() throws {
        // One telemetry strip: ⚒ 100  ◷ 37:48  ↑ 380k  ↓ 12k (pp, 2026-10-21).
        let split = try card(try cardItem(usage: [
            "toolCalls": 100, "tokens": 502, "durationMs": 2_268_000,
            "inputTokens": 380_000, "outputTokens": 12_000,
        ]))
        #expect(SubAgentProgress.metrics(for: split) == [
            SubAgentProgress.SubAgentMetric(symbol: "hammer", value: "100"),
            SubAgentProgress.SubAgentMetric(symbol: "clock", value: "37:48"),
            SubAgentProgress.SubAgentMetric(symbol: "arrow.up", value: "380k"),
            SubAgentProgress.SubAgentMetric(symbol: "arrow.down", value: "12k"),
        ])
    }

    @Test func runningCardClockTicksBetweenPublications() throws {
        // The engine's durationMs is measured at the last publication; the
        // panel adds the wall time elapsed since `updatedAt` so a running
        // card's clock keeps moving between task events (pp, 2026-10-21 实时).
        let published = "2026-10-21T14:00:00.000Z"
        let running = try card(try cardItem(status: "running",
            usage: ["toolCalls": 3, "durationMs": 60_000], updatedAt: published))
        let now = try #require(SubAgentProgress.date(published)?.addingTimeInterval(12))
        #expect(SubAgentProgress.metrics(for: running, now: now) == [
            SubAgentProgress.SubAgentMetric(symbol: "hammer", value: "3"),
            SubAgentProgress.SubAgentMetric(symbol: "clock", value: "1:12"),
        ])
        // No clock reference (the terminal render path): the stored value.
        #expect(SubAgentProgress.liveDurationMs(for: running, now: nil) == 60_000)
    }

    @Test func finishedCardKeepsTheEnginesFinalDuration() throws {
        let published = "2026-10-21T14:00:00.000Z"
        let done = try card(try cardItem(status: "done",
            usage: ["durationMs": 60_000], updatedAt: published))
        let later = try #require(SubAgentProgress.date(published)?.addingTimeInterval(3_600))
        #expect(SubAgentProgress.liveDurationMs(for: done, now: later) == 60_000)
    }

    @Test func runningCardWithoutAPublicationTimeStaysFrozen() throws {
        // The wire always carries `updatedAt`; an unparsable stamp is the only
        // way the card has none, and then the engine's number is all we know.
        let running = try card(try cardItem(status: "running",
            usage: ["durationMs": 5_000], updatedAt: "not-a-timestamp"))
        #expect(SubAgentProgress.liveDurationMs(for: running, now: Date()) == 5_000)
    }

    @Test func metricsStripOmitsTheWireCounterWithoutASplit() throws {
        // The wire's single counter is a context estimate, not a total: without
        // the transcript split the strip shows only tools and time (宁缺勿假).
        let plain = try card(try cardItem(usage: ["toolCalls": 7, "tokens": 33_555, "durationMs": 24_723]))
        #expect(SubAgentProgress.metrics(for: plain) == [
            SubAgentProgress.SubAgentMetric(symbol: "hammer", value: "7"),
            SubAgentProgress.SubAgentMetric(symbol: "clock", value: "0:24"),
        ])
    }

    @Test func metricsStripDropsMissingAndZeroCounters() throws {
        let bare = try card(try cardItem())
        #expect(SubAgentProgress.metrics(for: bare).isEmpty)
        let zeros = try card(try cardItem(usage: ["toolCalls": 0, "tokens": 0, "durationMs": 0]))
        #expect(SubAgentProgress.metrics(for: zeros).isEmpty)
        // A one-sided split keeps the side it has.
        let inputOnly = try card(try cardItem(usage: ["inputTokens": 1_000]))
        #expect(SubAgentProgress.metrics(for: inputOnly)
            == [SubAgentProgress.SubAgentMetric(symbol: "arrow.up", value: "1k")])
    }

    @Test func statsAccessibilityLabelReadsAsOneSentence() throws {
        // The badge dot, the badge word and the strip must not become separate
        // stops: one label, phase first, the unit words the strip omits.
        let full = try card(try cardItem(usage: [
            "toolCalls": 7, "durationMs": 24_723,
            "inputTokens": 17_593, "outputTokens": 6_398,
        ]))
        #expect(SubAgentProgress.statsAccessibilityLabel(for: full)
            == "运行中，7 个工具，用时 24.7 秒，输入 17.6k tokens，输出 6.4k tokens")
        let bare = try card(try cardItem())
        #expect(SubAgentProgress.statsAccessibilityLabel(for: bare) == "运行中")
        let zeros = try card(try cardItem(usage: ["toolCalls": 0, "tokens": 0, "durationMs": 0]))
        #expect(SubAgentProgress.statsAccessibilityLabel(for: zeros) == "运行中")
        let closed = try card(try cardItem(status: "done", usage: ["toolCalls": 3]))
        #expect(SubAgentProgress.statsAccessibilityLabel(for: closed) == "已完成，3 个工具")
        // A failed card speaks its failure, whatever the counters say.
        let failed = try card(try cardItem(status: "failed"))
        #expect(SubAgentProgress.statsAccessibilityLabel(for: failed) == "失败")
    }

    // MARK: Panel data (flat, pp 2026-10-08: 不分回合)

    @Test func panelListsOnlyActiveCardsInDispatchOrder() throws {
        let finished = try cardItem("a", order: 1, status: "done", description: "First")
        let running = try cardItem("b", order: 2, description: "Second")
        let later = try cardItem("c", order: 3)
        let items = [later, finished, running]
        // The session list keeps every top-level card, in dispatch order…
        let all = SubAgentProgress.sessionCards(inWindow: items, activeCards: [])
        #expect(all.map(\.id) == ["a", "b", "c"])
        // …while the flat strip is the active subset: the finished card exits (退场).
        #expect(SubAgentProgress.activeCards(inWindow: items, activeCards: []).map(\.id) == ["b", "c"])
    }

    @Test func activeStripCountsALaunchingCardAndAgesOutTheTerminalOne() throws {
        // A subagent still launching (async receipt) is active, exactly like a
        // running one — otherwise the dispatch would never earn a chip.
        let finished = try cardItem("a", order: 1, status: "done")
        let launched = try cardItem("b", order: 2, agents: asyncEntry())
        #expect(SubAgentProgress.activeCards(inWindow: [finished, launched], activeCards: []).map(\.id) == ["b"])
        // All-terminal sessions leave an empty strip (the capsule is gone too).
        #expect(SubAgentProgress.activeCards(inWindow: [finished], activeCards: []).isEmpty)
        #expect(SubAgentProgress.sessionCards(inWindow: [finished], activeCards: []).map(\.id) == ["a"])
    }

    @Test func selectionPrefersTheRequestedCardThenTheNewest() throws {
        let a = try cardItem("a", order: 1)
        let b = try cardItem("b", order: 2)
        let cards = SubAgentProgress.sessionCards(inWindow: [b, a], activeCards: [])
        #expect(cards.map(\.id) == ["a", "b"])
        #expect(SubAgentProgress.resolveSelection(cards, requested: "a")?.id == "a")
        // A request naming a card the session no longer holds falls to the newest.
        #expect(SubAgentProgress.resolveSelection(cards, requested: "missing")?.id == "b")
        #expect(SubAgentProgress.resolveSelection(cards, requested: nil)?.id == "b")
        // Nothing to show: no selection.
        #expect(SubAgentProgress.resolveSelection([], requested: "a") == nil)
    }

    @Test func selectionKeepsACompletedCardThatTheUserIsReading() throws {
        // The user opened a timeline card that has since finished: the session
        // list still holds it, so the id resolves and the final output stays
        // readable while the chip strip has already dropped it.
        let done = try cardItem("a", order: 1, status: "done")
        let running = try cardItem("b", order: 2)
        let cards = SubAgentProgress.sessionCards(inWindow: [done, running], activeCards: [])
        #expect(SubAgentProgress.resolveSelection(cards, requested: "a")?.id == "a")
        #expect(SubAgentProgress.activeCards(inWindow: [done, running], activeCards: []).map(\.id) == ["b"])
    }

    @Test func capsuleOpensTheNewestRunningCard() throws {
        let old = try cardItem("old", order: 1)
        let fresh = try cardItem("fresh", order: 2)
        let state = SubAgentProgress.capsuleState([old, fresh])
        #expect(state.runningCount == 2)
        #expect(state.latestRunningID == "fresh")
    }

    @Test func childrenFollowTheParentItemIdConvention() throws {
        let parent = try cardItem("card", order: 1)
        let tool = try item("t1", status: "done", order: 2,
                            content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let thinking = try item("r1", type: "system", status: "done", order: 3,
                                content: ["kind": "reasoning", "text": "hmm", "parentItemId": "card"])
        let mainTool = try item("m1", status: "done", order: 4, content: ["kind": "command", "command": "pwd"])
        let items = [parent, tool, thinking, mainTool]
        #expect(SubAgentProgress.children(of: "card", in: items).map(\.id) == ["t1", "r1"])
        #expect(SubAgentProgress.children(of: "m1", in: items).isEmpty)
    }

    // MARK: Panel activity list (pp 2026-10-05: 穿插)

    /// The panel's body is one chronological list, not per-kind sections: the
    /// activity rows keep the connector's publication order — reasoning, tool,
    /// reasoning, text — and nothing re-groups or re-orders them.
    @Test func panelActivityRowsInterleaveInTimelineOrder() throws {
        let parent = try cardItem("card", order: 1, status: "done")
        let firstThought = try item("r1", type: "system", status: "done", order: 2,
                                    content: ["kind": "reasoning", "text": "first thought", "parentItemId": "card"])
        let tool = try item("t1", status: "done", order: 3,
                            content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let secondThought = try item("r2", type: "reasoning", status: "done", order: 4,
                                     content: ["text": "second thought", "parentItemId": "card"])
        let reply = try item("m1", type: "message", status: "done", order: 5, role: "assistant",
                             content: ["text": "Step 1.", "parentItemId": "card"])
        let items = [parent, firstThought, tool, secondThought, reply]
        #expect(SubAgentProgress.activityRows(of: try card(parent), in: items).map(\.id)
            == ["r1", "t1", "r2", "m1"])
    }

    /// The panel applies the chat's own visibility gate, so rows the chat
    /// hides never enter the activity list: the empty reasoning dead row
    /// (2026-10-05) and a hidden status. Main-agent rows stay out entirely.
    @Test func panelActivityRowsDropWhatTheChatHides() throws {
        let parent = try cardItem("card", order: 1, status: "done")
        let deadRow = try item("r-empty", type: "system", status: "done", order: 2,
                               content: ["kind": "reasoning", "text": "", "signature": "sig", "parentItemId": "card"])
        let hiddenTool = try item("t-hidden", status: "hidden", order: 3,
                                  content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let tool = try item("t1", status: "done", order: 4,
                            content: ["kind": "command", "command": "pwd", "parentItemId": "card"])
        let mainRow = try item("m-main", type: "message", status: "done", order: 5, role: "assistant",
                               content: ["text": "outside"])
        #expect(SubAgentProgress.activityRows(of: try card(parent),
                                              in: [parent, deadRow, hiddenTool, tool, mainRow]).map(\.id)
            == ["t1"])
    }

    /// The two empty cases: a card nothing was attributed to, and a card whose
    /// rows sit outside the loaded window (the panel's not-loaded notice —
    /// its own facts still render, but there is no activity to list).
    @Test func panelActivityRowsAreEmptyWithoutRowsOrBeforeTheCardLoads() throws {
        let parentCard = try cardItem("card", order: 1)
        #expect(SubAgentProgress.activityRows(of: try card(parentCard), in: [parentCard]).isEmpty)
        let other = try cardItem("other", order: 1, status: "done")
        let otherTool = try item("t1", status: "done", order: 2,
                                 content: ["kind": "command", "command": "ls", "parentItemId": "other"])
        let items = [other, otherTool]
        #expect(!SubAgentProgress.isContentLoaded(try card(parentCard), in: items))
        #expect(SubAgentProgress.activityRows(of: try card(parentCard), in: items).isEmpty)
    }

    // MARK: Final output vs. the activity stream (pp 2026-10-15: 同文两遍)

    /// The 真机 defect: a finished card's final reply text is carried on TWO
    /// channels — the subagent's own message row (already in `activityRows`)
    /// and the notification receipt's `summary` (the pinned 「最终输出」). The
    /// panel rendered both, so the reply showed verbatim twice. The gate must
    /// suppress the pinned section exactly while a rendered row already holds
    /// that same text.
    @Test func theFinalOutputIsNotRepeatedWhenTheActivityStreamAlreadyShowsIt() throws {
        let reply = "我来支撑。已定位根因并给出方案。"
        let finished = try cardItem("card", order: 1, status: "done", summary: reply)
        let replyRow = try item("m1", type: "message", status: "done", order: 2, role: "assistant",
                                content: ["text": reply, "parentItemId": "card"])
        // The reply row is in the stream, so the section is suppressed.
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, replyRow]) == nil)
        // The stream still shows the reply exactly once.
        #expect(SubAgentProgress.activityRows(of: try card(finished), in: [finished, replyRow]).map(\.id) == ["m1"])
    }

    /// 宁缺勿假 — the reply is the only copy when no rendered row carries it,
    /// so it must still render: the row sits outside the loaded window, a
    /// killed notice carries no row, or the reply never became a row at all.
    @Test func theFinalOutputStillRendersWhenNoActivityRowCarriesIt() throws {
        let reply = "Recovered and verified."
        let finished = try cardItem("card", order: 1, status: "done", summary: reply)
        // No rows at all (a killed notice / a card loaded without its rows).
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished]) == reply)
        // A row exists but carries different text (the last line was a tool or
        // a shorter interim message, not the verbatim result).
        let tool = try item("t1", status: "done", order: 2,
                            content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let interim = try item("m1", type: "message", status: "done", order: 3, role: "assistant",
                               content: ["text": "let me check", "parentItemId": "card"])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, tool, interim]) == reply)
        // A row exists outside the card (belongs to another card): not shown.
        let otherRow = try item("o1", type: "message", status: "done", order: 4, role: "assistant",
                                content: ["text": reply, "parentItemId": "other"])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, otherRow]) == reply)
    }

    /// The comparison is text, not structure: whatever kind of visible row
    /// carries the verbatim reply — a plain message or a reasoning row that
    /// happens to hold it — the section is suppressed. A nil or blank summary
    /// never pins anything.
    @Test func theFinalOutputGateMatchesAnyRowCarryingTheText() throws {
        let reply = "Done."
        let finished = try cardItem("card", order: 1, status: "done", summary: reply)
        let reasoning = try item("r1", type: "reasoning", status: "done", order: 2,
                                 content: ["text": reply, "parentItemId": "card"])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, reasoning]) == nil)
        // Trailing whitespace the connector's tag strip vs. the row's newline
        // must not defeat the equal-text test.
        let padded = try cardItem("card", order: 1, status: "done", summary: "  \(reply)\n")
        let row = try item("m1", type: "message", status: "done", order: 2, role: "assistant",
                           content: ["text": reply, "parentItemId": "card"])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(padded), in: [padded, row]) == nil)
        // No summary, or a blank one, pins nothing.
        let none = try cardItem("card", order: 1, status: "done")
        #expect(SubAgentProgress.finalOutputSummary(of: try card(none), in: [none]) == nil)
        let blank = try cardItem("card", order: 1, status: "done", summary: "   ")
        #expect(SubAgentProgress.finalOutputSummary(of: try card(blank), in: [blank]) == nil)
    }

    // MARK: The gate's comparison surface (independent re-verification, 2026-10-16)

    /// The gate compares the **rendered** reply, not the raw wire payload: it
    /// runs `displayText` (which normalizes a message row through
    /// `TimelineText.message`) before the equal-text test. So a message whose
    /// stored text carries the connector's `\n\n[Attached file: …]` tail still
    /// matches a plain `summary` once the tail is stripped — the pinned section
    /// is suppressed, and the reply shows exactly once (the row), not twice.
    ///
    /// This is the boundary pp flagged: the tail must NOT defeat the dedup.
    /// Measured: `TimelineText.message(reply + tail) == reply`
    /// (`TimelineEntryPresentation.swift:191-195`), so the two sides agree.
    @Test func theFinalOutputGateMatchesDespiteAnAttachmentTailOnTheRow() throws {
        let reply = "已定位根因并给出方案。"
        let tail = "\n\n[Attached file: log.txt (text/plain, 12 bytes) at /tmp/log.txt]"
        let finished = try cardItem("card", order: 1, status: "done", summary: reply)
        let replyRow = try item("m1", type: "message", status: "done", order: 2, role: "assistant",
                                content: ["text": reply + tail, "parentItemId": "card"])
        // The row's rendered text drops the tail, so the plain summary still
        // matches and the section is suppressed.
        #expect(replyRow.displayText == reply)
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, replyRow]) == nil)
        // The stream still carries exactly one copy — the row.
        #expect(SubAgentProgress.activityRows(of: try card(finished), in: [finished, replyRow]).map(\.id) == ["m1"])
        // …and the one shown copy is the reply text (what the gate compared).
        #expect(replyRow.displayText.trimmingCharacters(in: .whitespacesAndNewlines) == reply)
    }

    /// The other direction of that boundary, pinned as measured behaviour: when
    /// the `summary` *itself* carries the attachment tail (so it differs from
    /// the row's tail-stripped `displayText`), the gate does not dedup and the
    /// section renders. This shape has no known producer — the tail is an
    /// attachment reference note minted for a **user** turn's content (Codex:
    /// `reference_note()` at `connector/runtimes/codex/sdk/runtime_client.py:29`;
    /// the Claude side mints the different, unbracketed `\n\nAttached files:\n-`
    /// list at `connector/runtimes/claude/turns/attachments.py:81`, which
    /// `displayText` does not strip), whereas `summary` folds a subagent's
    /// **assistant** `<result>` reply. So it is a documentation boundary, not a
    /// live defect. If a future producer ever writes the tail into the result,
    /// the visible reply would repeat once and this expectation is where that
    /// flips.
    @Test func theFinalOutputGateDoesNotDedupWhenSummaryKeepsTheTail() throws {
        let reply = "Recovered and verified."
        let tail = "\n\n[Attached file: log.txt (text/plain, 12 bytes) at /tmp/log.txt]"
        let finished = try cardItem("card", order: 1, status: "done", summary: reply + tail)
        let replyRow = try item("m1", type: "message", status: "done", order: 2, role: "assistant",
                                content: ["text": reply + tail, "parentItemId": "card"])
        // displayText keeps only `reply`; the summary keeps the tail → unequal.
        #expect(replyRow.displayText == reply)
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, replyRow]) == reply + tail)
    }

    /// The gate reads its candidate rows through `activityRows`, i.e. the same
    /// set the panel renders — nothing else. A visible row that carries the
    /// reply text but is *not* one of the card's activity rows (an unrelated
    /// main-agent row, or a hidden child) never suppresses the section, because
    /// the panel would not be rendering it in the activity stream.
    @Test func theFinalOutputGateOnlyConsultsThePanelsOwnActivityRows() throws {
        let reply = "All green."
        let finished = try cardItem("card", order: 1, status: "done", summary: reply)
        // A main-agent message row (no parentItemId) carries the same text but
        // is not part of this card's stream.
        let mainRow = try item("main", type: "message", status: "done", order: 2, role: "assistant",
                               content: ["text": reply])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, mainRow]) == reply)
        // A hidden child row carrying the text is dropped by isVisibleInChat, so
        // it is not in activityRows and cannot suppress either.
        let hidden = try item("h1", type: "message", status: "hidden", order: 3, role: "assistant",
                              content: ["text": reply, "parentItemId": "card"])
        #expect(SubAgentProgress.finalOutputSummary(of: try card(finished), in: [finished, hidden]) == reply)
    }

    // MARK: Lineage merge (pp 2026-10-09: 恢复别名卡)

    /// The two-card shape a legacy connector minted for a resumed task: the
    /// original dispatch card (whose child rows hang off it) and the
    /// SendMessage-keyed alias, which shares the task id in its `agents` map —
    /// the real 88a21126 pair and its join (`a11bd2c081f4d5efe`).
    private func resumeAliasItems() throws -> [V2TimelineItem] {
        try [
            cardItem("dispatch", order: 1, status: "running", description: "排查日志",
                     agents: ["t-resumed": ["status": "running"]]),
            item("r1", type: "system", status: "done", order: 2,
                 content: ["kind": "reasoning", "text": "thinking", "parentItemId": "dispatch"]),
            item("t1", status: "done", order: 3,
                 content: ["kind": "command", "command": "ls", "parentItemId": "dispatch"]),
            cardItem("alias", order: 4, status: "done", description: "排查日志",
                     agents: ["t-resumed": ["status": "completed"]], summary: "DONE"),
            item("m1", type: "message", status: "done", order: 5, role: "assistant",
                 content: ["text": "Step 1.", "parentItemId": "dispatch"]),
        ]
    }

    @Test func theAliasCardRendersTheDispatchCardsRows() throws {
        let items = try resumeAliasItems()
        let alias = try card(items[3])
        #expect(alias.taskIDs == ["t-resumed"])
        // The alias owns no rows of its own — the whole 真机 failure.
        #expect(SubAgentProgress.children(of: "alias", in: items).isEmpty)
        // The lineage merge renders the dispatch card's rows, in timeline order.
        #expect(SubAgentProgress.activityRows(of: alias, in: items).map(\.id) == ["r1", "t1", "m1"])
        // Symmetric: the dispatch card renders the same union.
        #expect(SubAgentProgress.activityRows(of: try card(items[0]), in: items).map(\.id) == ["r1", "t1", "m1"])
        // Lineage is the pair, one hop, by task id.
        #expect(SubAgentProgress.lineageIDs(of: alias, in: items) == ["alias", "dispatch"])
    }

    @Test func twoLineageCardsNeverListARowTwice() throws {
        let items = try resumeAliasItems()
        let merged = SubAgentProgress.activityRows(of: try card(items[3]), in: items)
        #expect(merged.count == Set(merged.map(\.id)).count)
        #expect(merged.count == 3)
    }

    @Test func aCardWithoutTaskIdsKeepsItsOwnRowsOnly() throws {
        // No `agents` map (a dispatch whose receipt never arrived): there is
        // nothing to join on, so the merge must not invent a lineage — even
        // when a same-named card sits right beside it.
        let bare = try cardItem("bare", order: 1, description: "同名任务")
        let twin = try cardItem("twin", order: 2, description: "同名任务",
                                agents: ["t-other": ["status": "running"]])
        let own = try item("own", status: "done", order: 3,
                           content: ["kind": "command", "command": "ls", "parentItemId": "bare"])
        let other = try item("other", status: "done", order: 4,
                             content: ["kind": "command", "command": "pwd", "parentItemId": "twin"])
        let items = [bare, twin, own, other]
        let parsed = try card(bare)
        #expect(parsed.taskIDs.isEmpty)
        #expect(SubAgentProgress.lineageIDs(of: parsed, in: items) == ["bare"])
        #expect(SubAgentProgress.activityRows(of: parsed, in: items).map(\.id) == ["own"])
    }

    @Test func twoDispatchesSharingOneTaskIDMerge() throws {
        // The other half of the join: a task id claimed by two cards merges
        // them, however the entries are spelled (map key vs named id).
        let first = try cardItem("first", order: 1, agents: ["shared-task": ["status": "running"]])
        let second = try cardItem("second", order: 2, agents: ["key": ["taskId": "shared-task", "status": "running"]])
        let row = try item("row", status: "done", order: 3,
                           content: ["kind": "command", "command": "ls", "parentItemId": "second"])
        let items = [first, second, row]
        #expect(try card(second).taskIDs == ["shared-task"])
        #expect(SubAgentProgress.lineageIDs(of: try card(first), in: items) == ["first", "second"])
        #expect(SubAgentProgress.activityRows(of: try card(first), in: items).map(\.id) == ["row"])
    }

    @Test func theLoadedGateFollowsTheLineage() throws {
        let items = try resumeAliasItems()
        let alias = try card(items[3])
        // 1. The alias card's own row is in the window.
        #expect(SubAgentProgress.isContentLoaded(alias, in: items))
        // 2. Only the lineage is in the window — the activity area renders, so
        //    the panel must not claim 「内容未加载」.
        let withoutAlias = items.filter { $0.id != "alias" }
        #expect(SubAgentProgress.isContentLoaded(alias, in: withoutAlias))
        // 3. Neither: no card, no rows — the neutral notice is honest.
        #expect(!SubAgentProgress.isContentLoaded(alias, in: withoutAlias.filter { $0.id != "dispatch" }))
    }

    @Test func aMainOnlyWindowLoadsActivityOnlyFromChildRows() throws {
        let cardRow = try cardItem("card", order: 1, status: "done")
        let child = try item("t1", status: "done", order: 2,
                             content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let parsed = try card(cardRow)
        // C2: a main-only window always holds the card itself (it is a main
        // row), so that row alone says nothing about the activity.
        #expect(!SubAgentProgress.isContentLoaded(parsed, in: [cardRow], windowExcludesAgentChildren: true))
        // A child row is the proof it can render.
        #expect(SubAgentProgress.isContentLoaded(parsed, in: [cardRow, child], windowExcludesAgentChildren: true))
        // The lineage merge keeps working: an alias card loads through its
        // sibling's child rows even in a main-only window.
        let items = try resumeAliasItems()
        let alias = try card(items[3])
        let withoutAlias = items.filter { $0.id != "alias" }
        #expect(SubAgentProgress.isContentLoaded(alias, in: withoutAlias, windowExcludesAgentChildren: true))
        // The panel's on-demand rows are child rows only (no card rows at all):
        // deriving the lineage from that list would collapse it to the alias id
        // and drop the dispatch sibling's rows — the C3 regression. The caller
        // passes the lineage it resolved from the window instead.
        let childRowsOnly = items.filter { SubAgentProgress.parentItemID($0) != nil }
        #expect(!SubAgentProgress.isContentLoaded(alias, in: childRowsOnly, windowExcludesAgentChildren: true))
        #expect(SubAgentProgress.isContentLoaded(alias, in: childRowsOnly, windowExcludesAgentChildren: true,
            lineage: ["alias", "dispatch"]))
        #expect(SubAgentProgress.activityRows(of: alias, in: childRowsOnly,
            lineage: ["alias", "dispatch"]).map(\.id) == ["r1", "t1", "m1"])
        // Outside a main-only window the card's own row still passes, exactly
        // as before this flag existed.
        #expect(SubAgentProgress.isContentLoaded(parsed, in: [cardRow]))
        #expect(SubAgentProgress.isContentLoaded(parsed, in: [cardRow], windowExcludesAgentChildren: false))
        // The sidecar-only case stays unloaded in both modes.
        #expect(!SubAgentProgress.isContentLoaded(parsed, in: [], windowExcludesAgentChildren: true))
        #expect(!SubAgentProgress.isContentLoaded(parsed, in: []))
    }

    // MARK: Main timeline filter (L2.1: keep only the dispatch card)

    @Test @MainActor func subagentRowsNeverEnterTheMainTimeline() throws {
        let tool = ChatTimelineRowModel(try item("t1", content: ["kind": "command", "command": "ls", "parentItemId": "card"]))
        let thinking = ChatTimelineRowModel(try item("r1", type: "system",
            content: ["kind": "reasoning", "text": "hmm", "parentItemId": "card"]))
        // The row projection still classifies them; only the main list drops them.
        #expect(tool.structure.groupKind == .agents("card"))
        #expect(thinking.structure.groupKind == .agents("card"))
        // Main-agent rows keep their existing groups.
        let mainTool = ChatTimelineRowModel(try item("m1", content: ["kind": "command", "command": "pwd"]))
        #expect(mainTool.structure.groupKind == .tools)
        #expect(TimelineGrouping.groups([tool, thinking], interactionTargets: []).isEmpty)
        // ...and they do not break the surrounding main-agent run: the rows that
        // stay keep the grouping they had before the filter.
        let second = ChatTimelineRowModel(try item("m2", order: 2, content: ["kind": "command", "command": "ls"]))
        let alone = TimelineGrouping.groups([mainTool, tool, thinking], interactionTargets: [])
        #expect(alone.map(\.kind) == [.single] && alone[0].rows.map(\.id) == ["m1"])
        let pair = TimelineGrouping.groups([mainTool, second, tool, thinking], interactionTargets: [])
        #expect(pair.map(\.kind) == [.tools] && pair[0].rows.map(\.id) == ["m1", "m2"])
    }

    @Test @MainActor func nestedAgentCallsStayOutAndKeepTheirCallCountTitle() throws {
        let first = ChatTimelineRowModel(try item("n1", content: ["kind": "agent_call", "parentItemId": "card"]))
        let second = ChatTimelineRowModel(try item("n2", content: ["kind": "agent_call", "parentItemId": "card"]))
        #expect(TimelineGrouping.groups([first, second], interactionTargets: []).isEmpty)
        // The `.agents` kind and its title stay on the model layer.
        let group = ChatTimelineGroup(kind: .agents("card"), rows: [first, second])
        #expect(group.title == "2 次 SubAgent 调用")
    }

    @Test @MainActor func theDispatchCardStaysInTheMainTimeline() throws {
        let card = ChatTimelineRowModel(try cardItem("card", order: 1))
        let child = ChatTimelineRowModel(try item("t1", order: 2,
            content: ["kind": "command", "command": "ls", "parentItemId": "card"]))
        // The card itself carries no parentItemId, so it keeps flowing into the
        // main tool run as an ordinary tool row.
        #expect(SubAgentProgress.parentItemID(card.value) == nil)
        // Alone it is a single-row group (the pre-existing lone-pending rule).
        let alone = TimelineGrouping.groups([card, child], interactionTargets: [])
        #expect(alone.count == 1 && alone[0].kind == .single)
        #expect(alone[0].rows.map(\.id) == ["card"])
        // Beside another main-agent tool it joins that run as before.
        let tool = ChatTimelineRowModel(try item("m1", order: 3, content: ["kind": "command", "command": "pwd"]))
        let joined = TimelineGrouping.groups([tool, card, child], interactionTargets: [])
        #expect(joined.map(\.kind) == [.tools] && joined[0].rows.map(\.id) == ["m1", "card"])
    }

    @Test @MainActor func anInteractionAnchorChildRowStaysVisibleAsItsOwnGroup() throws {
        let first = ChatTimelineRowModel(try item("m1", order: 1, content: ["kind": "command", "command": "ls"]))
        let second = ChatTimelineRowModel(try item("m2", order: 2, content: ["kind": "command", "command": "pwd"]))
        let card = ChatTimelineRowModel(try cardItem("card", order: 3))
        let anchor = ChatTimelineRowModel(try item("t1", order: 4,
            content: ["kind": "command", "command": "grep", "parentItemId": "card"]))
        let other = ChatTimelineRowModel(try item("t2", order: 5,
            content: ["kind": "command", "command": "cat", "parentItemId": "card"]))
        // Only the anchored child row survives, and it renders on its own so the
        // approval card can attach to it; the rest keeps the pre-filter grouping.
        let groups = TimelineGrouping.groups([first, second, card, anchor, other], interactionTargets: ["t1"])
        #expect(groups.count == 2)
        #expect(groups.map(\.kind) == [.tools, .single])
        #expect(groups[0].rows.map(\.id) == ["m1", "m2", "card"])
        #expect(groups.last?.rows.map(\.id) == ["t1"])
    }

    @Test @MainActor func theMainTimelineFilterLeavesThePanelAndCapsuleSourcesIntact() throws {
        let parent = try cardItem("card", order: 1)
        let tool = try item("t1", status: "done", order: 2,
                            content: ["kind": "command", "command": "ls", "parentItemId": "card"])
        let thinking = try item("r1", type: "system", status: "done", order: 3,
                                content: ["kind": "reasoning", "text": "hmm", "parentItemId": "card"])
        let items = [parent, tool, thinking]
        // Both consumers project the raw rows, never the grouped list.
        #expect(SubAgentProgress.topLevelCards(in: items).map(\.id) == ["card"])
        #expect(SubAgentProgress.children(of: "card", in: items).map(\.id) == ["t1", "r1"])
        let capsule = SubAgentProgress.capsuleState(items)
        #expect(capsule.isVisible && capsule.runningCount == 1 && capsule.latestRunningID == "card")
    }

    @Test @MainActor func subagentTextStaysOutOfTheTurnReply() throws {
        var user = try itemObject(id: "user", order: 1, text: "开工")
        user["type"] = "message"; user["role"] = "user"
        let question = ChatTimelineRowModel(try decode(user))
        let reply = ChatTimelineRowModel(try item("reply", type: "message", status: "done", order: 2,
                                                  content: ["text": "First"]))
        // The footer only exists once the turn's rows are all terminal.
        let card = ChatTimelineRowModel(try cardItem("card", order: 3, status: "done"))
        let step = ChatTimelineRowModel(try item("step", type: "message", status: "done", order: 4,
                                                 content: ["text": "Step 1.", "parentItemId": "card"]))
        let groups = TimelineGrouping.groups([question, reply, card, step], interactionTargets: [])
        let actions = TimelineTurnActions.build(groups: groups, suppressLatest: false)
        #expect(actions.count == 1)
        #expect(actions.values.first?.copyText == "First")
    }

    // MARK: Shared header subtitle

    @Test func headerSubtitleMatchesTheChatHeaderLine() throws {
        let meta: V2SessionMeta = try decode(try fixtureObject("snapshot")["session"] as! [String: Any])
        #expect(SessionHeaderSubtitle.text(metadata: meta, deviceName: "phone", fallbackRuntimeName: nil) == "Work · phone")
        // An unknown device is left out, never spelled as the raw connector
        // id: the old `?? connectorId` fallback put `conn_s2HhYD2EJC0…` in the
        // header on every cold start until the dashboard library landed
        // (b2052 device 2026-12-06). Reverting the fallback turns this red.
        #expect(SessionHeaderSubtitle.text(metadata: meta, deviceName: nil, fallbackRuntimeName: nil) == "Work")
        #expect(SessionHeaderSubtitle.text(metadata: nil, deviceName: "phone", fallbackRuntimeName: "Claude") == "Claude · phone")
        #expect(SessionHeaderSubtitle.text(metadata: nil, deviceName: nil, fallbackRuntimeName: nil)
            == String(localized: "Agent"))
    }
}

/// ios-subagent-capsule-glyph §2/§3/§7: the glyph's tool classification and
/// phase resolution (both pure), plus the capsule's single-card wiring.
@Suite struct SubAgentGlyphPhaseTests {
    private func item(_ id: String, type: String = "tool", status: String = "running", order: Int = 1,
                      content: [String: Any]) throws -> V2TimelineItem {
        var value = try itemObject(id: id, order: order)
        value["type"] = type; value["status"] = status; value["content"] = content
        return try decode(value)
    }

    private func cardItem(_ id: String = "card", order: Int = 1, status: String = "running",
                          agents: [String: Any]? = nil) throws -> V2TimelineItem {
        var content: [String: Any] = ["kind": "agent_call", "action": "invoke", "description": "排查服务状态"]
        if let agents { content["agents"] = agents }
        return try item(id, status: status, order: order, content: content)
    }

    // MARK: Classification (§2)

    @Test func toolClassMapsTheNameTable() {
        for name in ["Read", "Glob", "Grep", "WebFetch", "WebSearch", "NotebookRead",
                     "read", "glob", "grep", "web_search", "web_fetch", "list", "ls", "cat"] {
            #expect(SubAgentGlyphPhase.toolClass(name) == .scouting)
        }
        for name in ["Write", "Edit", "MultiEdit", "NotebookEdit", "str_replace_editor", "apply_patch",
                     "write", "edit", "create_file"] {
            #expect(SubAgentGlyphPhase.toolClass(name) == .writing)
        }
        // Everything neutral or unlisted is nil (宁缺勿假 — never guess).
        for name in ["Bash", "shell", "bash", "pwsh", "Agent", "Task", "SendMessage", "TodoWrite",
                     "AskUserQuestion", "mcp__tools__change_title", "CronList", "SomeVendorTool", ""] {
            #expect(SubAgentGlyphPhase.toolClass(name) == nil)
        }
    }

    @Test func toolClassIsCaseAndWhitespaceInsensitive() {
        #expect(SubAgentGlyphPhase.toolClass("read") == .scouting)
        #expect(SubAgentGlyphPhase.toolClass("READ") == .scouting)
        #expect(SubAgentGlyphPhase.toolClass("ReAd") == .scouting)
        #expect(SubAgentGlyphPhase.toolClass("  Read  ") == .scouting)
        #expect(SubAgentGlyphPhase.toolClass("WRITE") == .writing)
        #expect(SubAgentGlyphPhase.toolClass("  edit ") == .writing)
        // Case never turns a neutral into a class.
        #expect(SubAgentGlyphPhase.toolClass("Bash") == nil)
        #expect(SubAgentGlyphPhase.toolClass("bash") == nil)
        #expect(SubAgentGlyphPhase.toolClass("BASH") == nil)
    }

    // MARK: Resolution (§3.2, 连续 2 次同类才切 + 保持)

    @Test func resolveNeedsTwoAdjacentSameClassCalls() {
        #expect(SubAgentGlyphPhase.resolve(toolHistory: []) == nil)
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read"]) == nil)
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Read"]) == .scouting)
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Edit"]) == nil)
        // A single trailing flip is held: the newest run of ≥2 still wins.
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Read", "Edit"]) == .scouting)
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Edit", "Edit"]) == .writing)
        // Pure alternation has no stable phase.
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Edit", "Read", "Edit"]) == nil)
        // A neutral neither classifies nor breaks a run.
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Read", "Read", "Bash", "Read"]) == .scouting)
        // All-neutral / unknown history resolves to nothing.
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["Bash", "Bash"]) == nil)
        #expect(SubAgentGlyphPhase.resolve(toolHistory: ["mcp__x__y", "Unknown"]) == nil)
    }

    // MARK: Live phase for a card (§3.3)

    @Test func livePhaseReadsChildToolRowsInOrder() throws {
        let card = try cardItem("card", order: 1)
        let parsed = try #require(SubAgentProgress.card(card))
        // Children arrive unsorted in the array; orderSeq decides the history.
        let first = try item("t1", status: "done", order: 5,
                             content: ["kind": "command", "toolName": "Edit", "parentItemId": "card"])
        let second = try item("t2", status: "done", order: 6,
                             content: ["kind": "command", "name": "Edit", "parentItemId": "card"])
        #expect(SubAgentGlyphPhase.livePhase(for: parsed, in: [card, second, first]) == .writing)
        // With no child rows the lone lastToolName never forms a run.
        let lonely = try #require(SubAgentProgress.card(try cardItem("lonely", order: 2,
            agents: ["t1": ["status": "running", "lastToolName": "Read"]])))
        #expect(SubAgentGlyphPhase.livePhase(for: lonely, in: []) == nil)
    }

    // MARK: Capsule wiring (§3)

    @Test func capsuleGlyphPhaseIsSingleCardOnly() throws {
        let card = try cardItem("card", order: 1)
        let read1 = try item("r1", status: "done", order: 2,
                             content: ["kind": "command", "toolName": "Read", "parentItemId": "card"])
        let read2 = try item("r2", status: "done", order: 3,
                             content: ["kind": "command", "toolName": "Read", "parentItemId": "card"])
        let single = SubAgentProgress.capsuleState([card, read1, read2])
        #expect(single.runningCount == 1 && single.glyphPhase == .scouting)

        // Two running cards → nil, the icon auto-cycles.
        let second = try cardItem("second", order: 4)
        let pair = SubAgentProgress.capsuleState([card, read1, read2, second])
        #expect(pair.runningCount == 2 && pair.glyphPhase == nil)

        // A running card with no rows and no lastToolName → nil.
        let empty = try cardItem("empty", order: 5)
        #expect(SubAgentProgress.capsuleState([empty]).glyphPhase == nil)

        // A running card whose only history is a single lastToolName → nil (a
        // lone name never forms a run, so the glyph auto-cycles).
        let lone = try cardItem("lone", order: 6,
                                agents: ["t1": ["status": "running", "lastToolName": "Read"]])
        #expect(SubAgentProgress.capsuleState([lone]).glyphPhase == nil)
    }
}
