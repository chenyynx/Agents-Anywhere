import Foundation

/// Where a history page may end without splitting a step run.
///
/// The chat profile draws a run of consecutive reasoning/tool rows as one
/// step-group row (`TimelineChatGrouping`). History pages are cut by row
/// count, so a page whose oldest row is a step can be the later half of a run
/// that continues in the page before it: the group first drew as that half
/// and changed shape (and, before `TimelineStepGroupIdentity`, its id) when
/// the rest merged (device 2026-12-03 b1933). A page whose oldest main-line
/// row is anything else (a user message, assistant text, a card) starts a new
/// unit and cannot split a run.
nonisolated enum V2TurnBoundary {
    /// Extra reads one reader-visible page may make to reach a clean edge
    /// (on top of the page asked for). Turns run to 200+ events on device;
    /// four pages of 200 rows cover them, and a longer run still splits, with
    /// `TimelineStepGroupIdentity` keeping its row stable when the rest lands.
    static let maximumExtraPages = 3
    /// Turns per `pageBy=turn` history read. The server caps one page at
    /// 3000 rows by dropping whole turns, and the client window holds 3000
    /// rows, so a modest count keeps a prepend well under the window.
    static let turnsPerPage = 8

    /// True when the window's oldest main-line row cannot be the tail of a
    /// step run that continues in older history.
    static func edgeKeepsStepRunsWhole(_ items: [V2TimelineItem]) -> Bool {
        // Sub-agent children never join the main line; the first row that
        // does is the one that decides.
        guard let first = items.first(where: { !TimelineChatGrouping.isSubAgentChildRow($0) }) else {
            return true
        }
        return !TimelineChatGrouping.isStepRow(first)
    }
}
