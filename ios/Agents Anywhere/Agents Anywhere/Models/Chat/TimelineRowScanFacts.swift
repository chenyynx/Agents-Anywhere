import Foundation

/// The per-row JSON probes the timeline adapter runs over the whole window on
/// every refresh, computed once per row version.
///
/// A finished turn's rows never change again, yet each refresh re-read
/// `content.parentItemId`, the background hand-off flags and
/// `source.clientMessageId` from every row's wire tree (3,000+ rows on a long
/// session, b2035 device log: adapter refresh median 19 ms). The facts are a
/// pure function of the item, so `ChatTimelineRowModel` caches them until its
/// snapshot changes ("freezing" the settled rows), and only rows that moved
/// pay for the probes again.
struct TimelineRowScanFacts: Equatable {
    /// `content.parentItemId`: set on a sub-agent's child rows.
    let parentItemID: String?
    /// `TimelineTurnActions.isBackgroundHandoffRow`.
    let isBackgroundHandoff: Bool
    /// `source.clientMessageId` of a user row (the optimistic send's echo key);
    /// nil for every other role.
    let userClientMessageID: String?
    /// `V2TimelineItem.startsVisibleTurn`.
    let startsVisibleTurn: Bool

    init(_ item: V2TimelineItem) {
        parentItemID = SubAgentProgress.parentItemID(item)
        isBackgroundHandoff = TimelineTurnActions.isBackgroundHandoffRow(item)
        userClientMessageID = item.role == .user
            ? item.source["clientMessageId"]?.stringValue
            : nil
        startsVisibleTurn = item.startsVisibleTurn
    }

    /// The footer scan's view of this row (see `TimelineTurnActions.footerScan`).
    func footerEntry(for item: V2TimelineItem) -> TimelineTurnActions.FooterScanEntry {
        TimelineTurnActions.FooterScanEntry(
            id: item.id,
            isActive: item.status.isActive,
            updatedSeq: item.updatedSeq,
            isBackgroundHandoff: isBackgroundHandoff,
            isChildRow: parentItemID != nil)
    }
}

/// How many leading rows of a presentation window are unchanged since the
/// previous call: the same row object at the same index with the same
/// snapshot version. Pointer and integer compares only, so the whole window
/// costs microseconds; everything below the returned index is frozen and
/// its derived values can be reused.
///
/// The rows are held strongly on purpose: an `ObjectIdentifier` of a released
/// row can be reused by a new row at the same address, and a fresh row starts
/// at version 0 — a stale identifier could then claim a changed row is frozen.
@MainActor
struct TimelineRowPrefixTracker {
    private var objects: [ChatTimelineRowModel] = []
    private var versions: [Int] = []

    /// The number of rows the previous call saw.
    var count: Int { objects.count }

    mutating func update(_ rows: [ChatTimelineRowModel]) -> Int {
        let common = min(rows.count, objects.count)
        var prefix = 0
        while prefix < common,
              objects[prefix] === rows[prefix],
              versions[prefix] == rows[prefix].snapshotVersion {
            prefix += 1
        }
        if prefix < objects.count {
            objects.removeSubrange(prefix...)
            versions.removeSubrange(prefix...)
        }
        if prefix < rows.count {
            objects.reserveCapacity(rows.count)
            versions.reserveCapacity(rows.count)
            for row in rows[prefix...] {
                objects.append(row)
                versions.append(row.snapshotVersion)
            }
        }
        return prefix
    }

    mutating func reset() {
        objects.removeAll()
        versions.removeAll()
    }
}
