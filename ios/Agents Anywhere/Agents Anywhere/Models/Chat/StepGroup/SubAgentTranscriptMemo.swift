import Foundation

/// The SubAgent detail panel's grouping memo (pp 2026-12-04 「子代理消息多了会卡」).
///
/// The panel reads `chat.timeline.rows`, so every published flush of the
/// session — the main agent's own streaming included — re-evaluates its body.
/// Before this memo each pass regrouped the whole child transcript through
/// `TimelineChatGrouping.units` and rescanned every child row's text for the
/// 「最终输出」 duplicate check, on the main thread, even when none of the
/// card's rows had changed. A card with a few hundred rows paid that on every
/// tick.
///
/// The memo keys both results on a signature of exactly what they read: the
/// card, the runtime profile and, per visible row, its id, position
/// (`orderSeq`) and version (`updatedSeq`, `revision`, `contentHash`,
/// `status`, `turnId`). A row that
/// changes in any way the grouping could see moves its version, so a hit can
/// never serve a stale shape. The row models themselves are not cached: the
/// caller rebuilds them every pass, so a row moving between the live window
/// and the on-demand store keeps its current model.
@MainActor
final class SubAgentTranscriptMemo {
    /// One flush of the session's window, read once (pp 2026-12-04 review).
    /// `SessionTimelinePresentation` bumps `flushRevision` on every published
    /// change (a row's value, an insert, a drop, a reorder, a reveal settling),
    /// so (presentation, flushRevision) names one window exactly. Before, the
    /// panel body mapped the whole window through the observable `value`
    /// getter four to six times a pass (cards, activity, signature, lookup).
    struct WindowRead {
        /// Every row's item, in window order (`snapshot`: no per-row tracking).
        var items: [V2TimelineItem]
        /// The rows that hang under an Agent card: (parent card id, item).
        var children: [(parent: String, item: V2TimelineItem)]
        /// The window's own row models, for keeping a live row's reveal state.
        var modelsByID: [V2TimelineItemID: ChatTimelineRowModel]
    }

    /// Weak, so a new presentation at a recycled address never matches.
    private weak var windowOwner: SessionTimelinePresentation?
    private var windowRevision: Int?
    private var cachedWindow = WindowRead(items: [], children: [], modelsByID: [:])
    private weak var cardsOwner: SessionTimelinePresentation?
    private var cardsKey: (revision: Int, sidecar: [V2ActiveAgentCard])?
    private var cachedCards: [SubAgentCard] = []
    /// Running totals of window rebuilds and their cost, for the panel
    /// probe (it takes deltas; the memo knows nothing about diagnostics).
    private(set) var windowBuilds = 0
    private(set) var windowBuildSeconds: Double = 0

    /// The window for this flush; `rows` is read only when the flush moved.
    func window(of timeline: SessionTimelinePresentation) -> WindowRead {
        let revision = timeline.flushRevision
        if windowOwner === timeline, windowRevision == revision { return cachedWindow }
        let started = Date.timeIntervalSinceReferenceDate
        defer { windowBuildSeconds += Date.timeIntervalSinceReferenceDate - started }
        let rows = timeline.rows
        var items: [V2TimelineItem] = []
        items.reserveCapacity(rows.count)
        var children: [(parent: String, item: V2TimelineItem)] = []
        var models: [V2TimelineItemID: ChatTimelineRowModel] = [:]
        models.reserveCapacity(rows.count)
        for row in rows {
            let item = row.snapshot
            items.append(item)
            models[row.id] = row
            if case .agents(let parent) = row.structure.groupKind {
                children.append((parent, item))
            }
        }
        cachedWindow = WindowRead(items: items, children: children, modelsByID: models)
        windowOwner = timeline
        windowRevision = revision
        windowBuilds &+= 1
        return cachedWindow
    }

    /// `SubAgentProgress.sessionCards` for this flush and sidecar.
    func sessionCards(of timeline: SessionTimelinePresentation,
                      sidecar: [V2ActiveAgentCard]) -> [SubAgentCard] {
        let revision = timeline.flushRevision
        if cardsOwner === timeline, let key = cardsKey, key.revision == revision, key.sidecar == sidecar {
            return cachedCards
        }
        cachedCards = SubAgentProgress.sessionCards(inWindow: window(of: timeline).items,
                                                    activeCards: sidecar)
        cardsOwner = timeline
        cardsKey = (revision, sidecar)
        return cachedCards
    }

    private var unitsKey: Int?
    private var cachedUnits: [TimelineChatUnit] = []
    private var summaryKey: Int?
    private var summaryShown = false

    nonisolated static func signature(cardID: String,
                                      items: [V2TimelineItem],
                                      profile: CodeRuntimeProfile) -> Int {
        var hasher = Hasher()
        hasher.combine(cardID)
        hasher.combine(profile)
        hasher.combine(items.count)
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.orderSeq)
            hasher.combine(item.updatedSeq)
            hasher.combine(item.revision)
            hasher.combine(item.contentHash)
            hasher.combine(item.status)
            hasher.combine(item.turnId)
        }
        return hasher.finalize()
    }

    /// The grouped units for these rows; `build` runs only when the
    /// signature moved. `rebuilt` tells the caller whether it did.
    func units(cardID: String,
               items: [V2TimelineItem],
               profile: CodeRuntimeProfile,
               build: () -> [TimelineChatUnit]) -> (units: [TimelineChatUnit], rebuilt: Bool) {
        let key = Self.signature(cardID: cardID, items: items, profile: profile)
        if key == unitsKey { return (cachedUnits, false) }
        cachedUnits = build()
        unitsKey = key
        return (cachedUnits, true)
    }

    /// `SubAgentProgress.finalOutputSummary` over rows the caller already
    /// resolved: the trimmed summary, or nil while a rendered row already
    /// carries the same text. The row-text scan reruns only when the rows or
    /// the summary changed.
    func finalOutputSummary(summary raw: String?,
                            cardID: String,
                            items: [V2TimelineItem]) -> String? {
        guard let summary = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !summary.isEmpty else { return nil }
        var hasher = Hasher()
        hasher.combine(summary)
        hasher.combine(Self.signature(cardID: cardID, items: items, profile: .generic))
        let key = hasher.finalize()
        if key != summaryKey {
            summaryShown = items.contains {
                $0.displayText.trimmingCharacters(in: .whitespacesAndNewlines) == summary
            }
            summaryKey = key
        }
        return summaryShown ? nil : summary
    }
}
