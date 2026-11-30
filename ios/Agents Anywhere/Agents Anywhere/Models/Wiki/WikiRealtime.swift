import Foundation

/// Collects change hints between two UI refreshes.
///
/// The socket can deliver several `fs.changed` batches while one debounce
/// window is open. Only the union matters: the phone re-scans the whole vault,
/// so path-level diffs are never applied. `resync` wins over paths because a
/// resync means the Connector's list is deliberately incomplete.
nonisolated struct WikiRealtimeAccumulator: Equatable, Sendable {
    /// Bumped once per committed window; views observe it instead of timing.
    private(set) var revision = 0
    /// Sorted vault-relative paths from the last committed window.
    private(set) var paths: [String] = []
    /// The last committed window requested a full re-scan.
    private(set) var resync = false

    private var pendingPaths: Set<String> = []
    private var pendingResync = false

    var hasPending: Bool { pendingResync || !pendingPaths.isEmpty }

    mutating func receive(_ event: V2WikiChangeEvent) {
        guard event.type == "wiki.changed" else { return }
        if event.kind == "resync" {
            pendingResync = true
            pendingPaths.removeAll()
        } else {
            // A resync already covers this window; later path hints add
            // nothing the full scan will not see.
            guard !pendingResync else { return }
            for path in event.paths ?? [] where !path.isEmpty {
                pendingPaths.insert(path)
            }
        }
    }

    /// Drops the uncommitted window (vault switch, tab hidden): those paths
    /// belong to a feed nobody is listening to anymore.
    mutating func discardPending() {
        pendingPaths.removeAll()
        pendingResync = false
    }

    /// Publishes the open window. Returns false when nothing arrived.
    @discardableResult
    mutating func commit() -> Bool {
        guard hasPending else { return false }
        resync = pendingResync
        paths = pendingPaths.sorted()
        revision += 1
        pendingPaths.removeAll()
        pendingResync = false
        return true
    }

    /// Whether the last window can change this note's own body.
    ///
    /// Backlinks changed by other notes are picked up on the next visit: a
    /// full link walk (every note's body) per external edit would cost far
    /// more than the freshness it buys.
    func affectsNote(_ path: String) -> Bool {
        resync || paths.contains(path)
    }
}
