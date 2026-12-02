import Foundation

/// Keeps a step group's address stable while its rows grow at either end.
///
/// `TimelineChatGrouping` names a group after its first step (`steps:<id>`).
/// That is stable while a live group grows at the bottom, but history paging
/// cuts the window by row count, so a group that straddles the page edge
/// first arrives as its later half. When the older page merges, the group's
/// first step changes, its id changes, and every consumer keyed by the id
/// sees a brand-new row: the reader's anchor is lost (device 2026-12-03 b1933,
/// `reanchor successor(lost-row)` Δ46 pt), the measured height is dropped and
/// the row is re-estimated mid-glide.
///
/// This pass maps each freshly grouped step unit back to the address it had in
/// the previous pass:
/// 1. a group whose **last** row was the last row of a previous group keeps
///    that group's id (prepend: older steps joined at the top);
/// 2. otherwise a group whose **first** row was the first row of a previous
///    group keeps that id (append: the live tail grew; normally already equal);
/// 3. otherwise the grouping's own id stands, made unique if an earlier
///    carried id already holds it.
/// Each previous id is handed out at most once per pass, so a group that later
/// splits (a turn-boundary repair) keeps its id on exactly one side.
///
/// The mapping is a pure function of (previous output, new units), so an
/// unchanged input yields the same ids and the adapter's prefix reuse
/// (`TimelineChatGroupingCache.reusableUnitCount`) stays valid: the carried
/// prefix gets the very ids it had last time.
nonisolated struct TimelineStepGroupIdentity {
    private var idByLastRow: [String: String] = [:]
    private var idByFirstRow: [String: String] = [:]
    /// How many groups the last pass carried under an id that differs from
    /// the grouping's own (diagnostics: `timeline.group.identity`).
    private(set) var lastCarriedCount = 0

    mutating func reset() {
        idByLastRow.removeAll()
        idByFirstRow.removeAll()
        lastCarriedCount = 0
    }

    mutating func stabilize(_ units: [TimelineChatUnit]) -> [TimelineChatUnit] {
        var claimed = Set<String>()
        var nextByLast: [String: String] = [:]
        var nextByFirst: [String: String] = [:]
        nextByLast.reserveCapacity(idByLastRow.count)
        nextByFirst.reserveCapacity(idByFirstRow.count)
        var carried = 0
        var output: [TimelineChatUnit] = []
        output.reserveCapacity(units.count)

        // Pass 1: decide each group's id from the previous pass's map. Rule 1
        // wins over rule 2 across the whole array, so a split group's old id
        // goes to the half that kept its last row regardless of order.
        var decided: [Int: String] = [:]
        for (index, unit) in units.enumerated() {
            guard case let .stepGroup(_, rowIDs) = unit,
                  let last = rowIDs.last,
                  let previous = idByLastRow[last],
                  !claimed.contains(previous) else { continue }
            decided[index] = previous
            claimed.insert(previous)
        }
        for (index, unit) in units.enumerated() where decided[index] == nil {
            guard case let .stepGroup(_, rowIDs) = unit,
                  let first = rowIDs.first,
                  let previous = idByFirstRow[first],
                  !claimed.contains(previous) else { continue }
            decided[index] = previous
            claimed.insert(previous)
        }

        // Pass 2: build the output; fresh ids must not collide with a carried
        // one (the carried id names a row that may now sit inside this group).
        for (index, unit) in units.enumerated() {
            guard case let .stepGroup(group, rowIDs) = unit else {
                output.append(unit)
                continue
            }
            var id: String
            if let carriedID = decided[index] {
                id = carriedID
            } else {
                id = group.id
                if claimed.contains(id) {
                    var suffix = 2
                    while claimed.contains("\(group.id)#\(suffix)") { suffix += 1 }
                    id = "\(group.id)#\(suffix)"
                }
                claimed.insert(id)
            }
            if let first = rowIDs.first { nextByFirst[first] = id }
            if let last = rowIDs.last { nextByLast[last] = id }
            if id == group.id {
                output.append(unit)
            } else {
                carried += 1
                output.append(.stepGroup(group.withID(id), rowIDs: rowIDs))
            }
        }
        idByLastRow = nextByLast
        idByFirstRow = nextByFirst
        lastCarriedCount = carried
        return output
    }
}

extension TimelineStepGroup {
    /// The same group under another address.
    nonisolated func withID(_ id: String) -> TimelineStepGroup {
        TimelineStepGroup(id: id, steps: steps, summary: summary,
                          hasInterruptedStep: hasInterruptedStep)
    }
}
