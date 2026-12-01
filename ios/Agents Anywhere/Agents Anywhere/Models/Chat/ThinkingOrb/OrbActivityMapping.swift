import Foundation

/// The orb's raw activity signals for one chat page (§6.1). Pure data; the
/// priority between them lives in `OrbActivityResolver`.
struct OrbActivitySignals {
    /// The projected runtime status, only while live facts are fresh.
    var status: V2RuntimeStatus?
    /// A visible interaction notice the user can answer right now.
    var hasRespondableNotice: Bool
    /// Running top-level SubAgents — the capsule's own count.
    var runningSubagentCount: Int
    var hasActiveToolItem: Bool
    var hasActiveCompactItem: Bool
    var isStreamingAssistantText: Bool
    var hasActiveReasoningItem: Bool
}

/// The orb's one priority table: top to bottom, the first hit wins.
///
/// Everything the signals cannot prove (a queued turn, a submit window, the
/// stopping / blocked / error / unknown states) falls through to the final
/// scan — the requirement's allowed fallback, not a gap.
enum OrbActivityResolver {
    static func resolve(_ s: OrbActivitySignals) -> OrbActivity {
        if s.hasRespondableNotice || s.status == .waitingApproval { return .waitingForUser }
        if s.runningSubagentCount > 0 { return .parallelWork }
        if s.hasActiveToolItem { return .toolRunning }
        if s.hasActiveCompactItem { return .summarizing }
        if s.isStreamingAssistantText { return .writing }
        if s.hasActiveReasoningItem { return .thinking }
        return .toolRunning
    }
}

extension SessionChatModel {
    /// Collects the orb's signals from this page's live sources (§6.1). The
    /// row read mirrors `SubAgentToolbarSlot` — presented rows plus the
    /// projection's active-card sidecar — so the orb and the toolbar entry can
    /// never disagree about what is running. Every item predicate reuses the
    /// presentation's own definitions; nothing is re-derived here.
    var orbActivitySignals: OrbActivitySignals {
        // The page reads the orb on every body pass (the drawer's motion
        // re-runs it continuously). Cache against the inputs the signals are
        // derived from so a re-render does not walk every row and card.
        var hasher = Hasher()
        hasher.combine(timeline.flushRevision)
        hasher.combine(session.runtime.isFresh)
        hasher.combine(String(describing: session.runtime.state?.status))
        hasher.combine(session.notices.notices.count)
        for notice in session.notices.notices {
            hasher.combine(notice.notice.revision)
        }
        for card in session.activeAgentCards {
            hasher.combine(card)
        }
        let key = hasher.finalize()
        if let cached = orbSignalsCache, cached.key == key {
            return cached.value
        }
        let fresh = session.runtime.isFresh
        // One pass over the window, no copies of the whole row array
        // (b1891 stacks: every streaming flush missed this cache and the
        // old shape mapped ~3000 rows, keyed them into a dictionary and
        // sorted them by string id just to count running SubAgents — inside
        // the page body, during drawer motion and scrolling).
        //
        // Same predicates as before, ordered cheapest first: only Agent
        // cards reach the capsule (its count reads nothing else), and only
        // rows that can be active reach the parent lookup.
        var agentItems: [V2TimelineItem] = []
        var mainToolIsActive = false
        var hasActiveCompactItem = false
        var isStreamingAssistantText = false
        var hasActiveReasoningItem = false
        for row in timeline.rows {
            let item = row.value
            let isAgentCall = SubAgentProgress.isAgentCall(item)
            if isAgentCall { agentItems.append(item) }
            let statusActive = item.status.isActive
            let compactType = item.type == .system || item.type == .marker
            guard statusActive || compactType else { continue }
            // Sub-agent child rows never drive the main turn's phase. Their
            // running tools/thinking otherwise pin the page to `usingTool` /
            // `thinking`, which hides the main agent's own tool cue and leaks
            // the child's thinking into the working row (pp 2026-11-16).
            guard SubAgentProgress.parentItemID(item) == nil else { continue }
            // A running Agent dispatch stays `running` for the whole
            // subagent lifetime; counting it as the main turn's tool work
            // pinned `ChatTurnPhase` at `usingTool` (pp device 2026-11-16,
            // b1258). The orb already prefers `parallelWork` while a card runs.
            if !mainToolIsActive, statusActive, !isAgentCall,
               TimelineEntryPresentation.isToolKindItem(item) {
                mainToolIsActive = true
            }
            if !hasActiveCompactItem, compactType,
               TimelineEntryPresentation.isCompactItem(item),
               TimelineEntryPresentation.isActiveCompactItem(item) {
                hasActiveCompactItem = true
            }
            if !isStreamingAssistantText,
               item.status == .pending || item.status == .running,
               item.type == .message, item.role == .assistant {
                isStreamingAssistantText = true
            }
            if !hasActiveReasoningItem, statusActive, item.isReasoning {
                hasActiveReasoningItem = true
            }
        }
        // The capsule count reads the full window: the cards are top-level
        // rows. Only Agent cards affect it, so the window is narrowed to them.
        let runningSubagentCount = SubAgentProgress.topLevelCards(
            in: SubAgentProgress.capsuleItems(inWindow: agentItems,
                                              activeCards: session.activeAgentCards))
            .filter { $0.phase.isActive }.count
        let value = OrbActivitySignals(
            status: fresh ? session.runtime.state?.status : nil,
            hasRespondableNotice: session.notices.visibleNotices.contains { $0.canRespond(fresh: fresh) },
            runningSubagentCount: runningSubagentCount,
            hasActiveToolItem: mainToolIsActive,
            hasActiveCompactItem: hasActiveCompactItem,
            isStreamingAssistantText: isStreamingAssistantText,
            hasActiveReasoningItem: hasActiveReasoningItem)
        orbSignalsCache = (key, value)
        return value
    }

    var orbActivity: OrbActivity { OrbActivityResolver.resolve(orbActivitySignals) }
}
