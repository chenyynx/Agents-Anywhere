import Foundation
import Synchronization

/// Running count of held rows whose `orderSeq` a merge changed
/// (`timeline.row.moved`), across sessions. Diagnostics probes read deltas
/// per frame window (pp 2026-12-04: `subagent.frame` rowMoved), so a hitchy
/// window can be matched to server reorders without parsing the log.
/// An atomic so any merge path may bump it.
nonisolated enum TimelineMoveCounter {
    private static let moved = Atomic<Int>(0)

    static func bump(by count: Int = 1) {
        guard count > 0 else { return }
        moved.add(count, ordering: .relaxed)
    }

    /// Rows held in both windows whose `orderSeq` differs: the moves a
    /// wholesale replacement (snapshot, reset) carries without a per-row
    /// `timeline.row.moved` line.
    static func movedCount(from old: [V2TimelineItem], to new: [V2TimelineItem]) -> Int {
        guard !old.isEmpty, !new.isEmpty else { return 0 }
        var orders: [String: Int] = [:]
        orders.reserveCapacity(old.count)
        for item in old { orders[item.id] = item.orderSeq }
        var count = 0
        for item in new {
            if let before = orders[item.id], before != item.orderSeq { count += 1 }
        }
        return count
    }

    static var value: Int { moved.load(ordering: .relaxed) }
}
