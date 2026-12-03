import Foundation
import Synchronization

/// Running count of held rows whose `orderSeq` a merge changed
/// (`timeline.row.moved`), across sessions. Diagnostics probes read deltas
/// per frame window (pp 2026-12-04: `subagent.frame` rowMoved), so a hitchy
/// window can be matched to server reorders without parsing the log.
/// An atomic so any merge path may bump it.
nonisolated enum TimelineMoveCounter {
    private static let moved = Atomic<Int>(0)

    static func bump() { moved.add(1, ordering: .relaxed) }

    static var value: Int { moved.load(ordering: .relaxed) }
}
