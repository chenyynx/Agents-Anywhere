import SwiftUI

/// The product data the collection controller needs. C4 adapts the chat model
/// to this protocol; the C3 gate implements it with synthetic rows, so the
/// container and measurement machinery are exercised without a live session.
@MainActor
protocol TimelineCollectionContentProviding: AnyObject {
    /// Bumped whenever the item list or any signature-bearing field changes.
    /// The representable's update calls `reloadFromContent` on every SwiftUI
    /// evaluation; the controller only re-applies when this value moves.
    var contentGeneration: Int { get }
    var itemCount: Int { get }
    func item(at index: Int) -> TimelineListItem
    func contentSignature(for item: TimelineListItem) -> TimelineContentSignature
    func heightKey(for item: TimelineListItem, width: CGFloat) -> TimelineHeightKey
    func estimateKind(for item: TimelineListItem) -> TimelineHeightEstimateKind
    func heightPolicy(for item: TimelineListItem) -> TimelineRowHeightPolicy
    func measurementContent(for item: TimelineListItem) -> TimelineMeasurementContent

    /// The gap the layout leaves *after* this item. The Code page's rows carry
    /// the official `rowMargins` (5/16/5/16) themselves, so they report 0;
    /// the Chat-era 20 pt gap would otherwise double the inter-message
    /// spacing (device report 2026-10-23: rows sat ~60 pt apart).
    func itemSpacing(after item: TimelineListItem) -> CGFloat

    /// The real row view, used both by the cell and by the offscreen measurer.
    /// Both must build the same hierarchy; that equality is the C3
    /// measurement-consistency gate.
    func rowView(for item: TimelineListItem) -> AnyView

    /// Width-aware row entry used by the live list: the adapter passes the
    /// collection column so a text leaf can start building its block views
    /// while the cell is still offscreen. Gates and fixtures keep the
    /// width-less entry point.
    func rowView(for item: TimelineListItem, width: CGFloat) -> AnyView

    /// The C5/M2 TextKit 2 path: a static assistant body whose blocks the
    /// controller can measure synchronously before apply. Nil means "keep the
    /// hosting cell" — unsupported blocks, streaming rows, attachments, folds
    /// and every non-assistant row return nil.
    func assistantMarkdown(for item: TimelineListItem) -> AssistantMarkdownDocument?

    /// The exact height of a settled Code message group. The Code page hosts
    /// every message itself, so `assistantMarkdown` stays nil there; without
    /// this hook the layout would start each group on an estimate and correct
    /// it when the cell first became visible (the device's scroll movement).
    /// Nil for non-Code items and for groups whose text is still streaming.
    func measuredCodeGroupHeight(for item: TimelineListItem, width: CGFloat) -> CGFloat?

    /// The official `SessionRowHeightEstimator` value for a row the reader has
    /// never seen: `max(显示行数 × 行高 × 0.9, 44)`, width capped at 580 pt and
    /// each block's lines capped at 15 (EVIDENCE `EVIDENCE/est-r1/FINDINGS.md`).
    /// Used only as the fallback when no structural height exists; a nil
    /// answer keeps the layout's coarse `.row` estimate.
    func officialEstimateHeight(for item: TimelineListItem, width: CGFloat) -> CGFloat?

    /// The official height contract for this row: the cell measures itself once
    /// when unmeasured and reports later content-height changes; the
    /// controller/layout must not pre-measure or poll it. Code message rows use
    /// this path; the Chat rows keep the legacy polling path until they are
    /// migrated.
    func usesCellReportedHeight(for item: TimelineListItem) -> Bool

    /// A row whose height is a state constant rather than a measurement
    /// (the paging sentinel: 36 pt while a page loads, 0 pt when idle).
    /// The layout uses this value directly instead of the height cache, so a
    /// loading→idle flip cannot keep the previous height. Nil means the row
    /// is measured/estimated as usual. A protocol requirement, not an
    /// extension-only helper: the layout reads it through an existential.
    func layoutFixedHeight(for item: TimelineListItem) -> CGFloat?

    /// The C5/M4 streaming path: the same TextKit cell renders settled blocks
    /// and hosts the revealing tail in the existing Markdown view. Nil means
    /// the row stays on the hosting path (unsupported blocks, attachments,
    /// notices, or a non-assistant row).
    func assistantStreamingDocument(for item: TimelineListItem) -> AssistantStreamingDocument?

    /// The reveal state for the streaming row (timeline anchor, character
    /// total, whether the text stopped growing). Kept separate from the
    /// document so frame ticks do not rebuild parsed blocks.
    func assistantStreamingReveal(for item: TimelineListItem) -> StreamingRevealState?

    /// The cell's reveal driver finished its final fade. The provider drops
    /// its reveal ownership so the next apply measures and configures the
    /// static body (which installs the turn-action footer).
    func streamingRevealDidFinish(for item: TimelineListItem)

    /// The text-only turn action footer for a TextKit assistant row. Nil for
    /// rows whose footer includes a variable-height file-change summary (those
    /// keep hosting) and for every hosting row.
    func assistantTurnFooter(for item: TimelineListItem) -> AssistantTurnFooter?

    /// The footer the TextKit cell hosts at a fixed height. Covers the action
    /// row and, from M4.3, the file-change summary. Nil keeps the row on the
    /// hosting path (or means the turn has no footer).
    func assistantFooter(for item: TimelineListItem) -> AssistantFooterHost?

    /// Any of the item's rows still carries a deferred summary instead of its
    /// real content (`V2TimelineItem.isDeferred`). A pre-apply measurement of
    /// such a row measures the summary's text, not the row's; the content
    /// arrives later under a new revision and the height grows anyway.
    func isContentDeferred(for item: TimelineListItem) -> Bool

    /// Row ids contained in a top-level item. A group contains several; the
    /// history anchor maps a row id back to its group item.
    func rowIDs(in item: TimelineListItem) -> [String]
    /// Rows that physically belong to this item. The history prompt aliases
    /// the first timeline row in `rowIDs` for the prepend's first-row check,
    /// but it must not alias it for anchor matching: that would resolve the
    /// anchor to the prompt at y=0 and scroll the loaded page to its top.
    func anchorRowIDs(in item: TimelineListItem) -> [String]
    func item(containingRow rowID: String) -> TimelineListItem?
    /// Durable order of a row. The history anchor uses it when a prepend
    /// regroups the rows and the anchor's row id no longer resolves.
    func orderSeq(forRowID rowID: String) -> Int?

    func interactionState() -> TimelineLayoutInteractionState

    /// Both are protocol requirements (not extension-only helpers): the
    /// representable calls them through an existential, and an extension-only
    /// method would statically dispatch to the no-op default instead of the
    /// product adapter's implementation.
    func prepareForUpdate()
    func applyTypography(_ snapshot: TimelineTypographySnapshot)
    /// The stage split of the refresh that ran since the last call, then
    /// cleared; nil when no refresh ran. Diagnostics only
    /// (`timeline.reload.cost`).
    func takeRefreshCost() -> [String: String]?
}

extension TimelineCollectionContentProviding {
    /// Providers that do not care about the column keep the width-less entry.
    func rowView(for item: TimelineListItem, width: CGFloat) -> AnyView {
        rowView(for: item)
    }

    /// Synthetic providers have no prompt alias; their row ids are their
    /// physical rows.
    func anchorRowIDs(in item: TimelineListItem) -> [String] { rowIDs(in: item) }

    /// The C3 gate's synthetic rows have no durable order.
    func orderSeq(forRowID rowID: String) -> Int? { nil }

    /// Marks the provider's item list stale before the representable reads
    /// `contentGeneration`. The C3 gate's synthetic model wants no work here.
    func prepareForUpdate() {}

    /// The C3 synthetic model has none of the Code page's in-row margins, so
    /// it keeps the list's historical gap.
    func itemSpacing(after item: TimelineListItem) -> CGFloat {
        TimelineListMetrics.itemSpacing
    }

    /// No state-constant rows in the C3 model.
    func layoutFixedHeight(for item: TimelineListItem) -> CGFloat? { nil }

    /// The C3 synthetic model keeps every row on the hosting path.
    func assistantMarkdown(for item: TimelineListItem) -> AssistantMarkdownDocument? { nil }

    func isContentDeferred(for item: TimelineListItem) -> Bool { false }
    func measuredCodeGroupHeight(for item: TimelineListItem, width: CGFloat) -> CGFloat? { nil }
    func officialEstimateHeight(for item: TimelineListItem, width: CGFloat) -> CGFloat? { nil }
    func usesCellReportedHeight(for item: TimelineListItem) -> Bool { false }
    func assistantStreamingDocument(for item: TimelineListItem) -> AssistantStreamingDocument? { nil }
    func assistantStreamingReveal(for item: TimelineListItem) -> StreamingRevealState? { nil }
    func streamingRevealDidFinish(for item: TimelineListItem) {}
    func assistantTurnFooter(for item: TimelineListItem) -> AssistantTurnFooter? { nil }

    /// C3's synthetic rows and the M4 gate have no footer; the M3 gate only
    /// needs the action row, so the default wraps its `assistantTurnFooter`.
    func assistantFooter(for item: TimelineListItem) -> AssistantFooterHost? {
        guard let footer = assistantTurnFooter(for: item) else { return nil }
        return AssistantFooterHost(
            height: SessionTurnActionsRow.rowHeight,
            view: AnyView(SessionTurnActionsRow(
                copyText: footer.copyText,
                timestampText: footer.timestampText)))
    }

    /// Typography changes every height key. The C3 gate's synthetic rows keep
    /// one fixed scale and use this default; the product adapter overrides it.
    func applyTypography(_ snapshot: TimelineTypographySnapshot) {}
    func takeRefreshCost() -> [String: String]? { nil }
}
