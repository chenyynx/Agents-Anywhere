import Foundation

/// Incremental front end for `TimelineChatGrouping.units`.
///
/// A stream tick replaces only the tail of the wire rows, yet the chat profile
/// re-grouped the whole timeline on every refresh — `adapter.group` was
/// 3.8 ms of the 7.1 ms `adapter.refresh` on the 2026-11-08 device probe. The
/// cache keeps the previous input, one cheap fingerprint per row and the units
/// they produced. When the input differs only in a suffix it reuses the
/// prefix's units and re-groups from the unit that contains the first changed
/// row; anything it cannot prove safe falls back to a full rebuild.
///
/// The contract is equivalence: for every input the returned units must equal
/// `TimelineChatGrouping.units` field for field. `TimelineChatGroupingCacheTests`
/// compares the two over random sequences and mutations; that test is the
/// guard against a fingerprint that misses a grouping input.
nonisolated struct TimelineChatGroupingCache {
    /// Every `V2TimelineItem` field the grouping and a step unit's payload
    /// read. `raw` is deliberately not compared: the wire tree is large and
    /// `contentHash`/`revision`/`updatedSeq` already move whenever the payload
    /// does — with one protocol exception, the deferred summary row, which is
    /// why `contentDeferred` is in the fingerprint.
    private nonisolated struct RowFingerprint: Hashable {
        let id: String
        let orderSeq: Int
        let type: V2TimelineItemType
        let role: V2MessageRole?
        let turnID: V2TurnID?
        let status: V2TimelineItemStatus
        let revision: Int
        let updatedSeq: Int
        let contentHash: String
        let displayText: String
        let contentKind: String?
        let parentItemID: String?
        let nativeMessageID: String?
        let sourceItemID: String?
        /// The deferred window's summary rows keep the complete row's
        /// `revision`/`updatedSeq`/`contentHash` on purpose
        /// (`server/…/timeline_store.py` `build_stub_content`), so they are
        /// the one wire shape where the payload changes while every other
        /// fingerprinted field stays equal. Without this flag the full row
        /// that replaces a stub after a tap looks like "same input" and the
        /// cached step payload (Write verb, Edit diff stat, truncated
        /// command) stays stale forever.
        let contentDeferred: Bool

        init(_ item: V2TimelineItem) {
            id = item.id
            orderSeq = item.orderSeq
            type = item.type
            role = item.role
            turnID = item.turnId
            status = item.status
            revision = item.revision
            updatedSeq = item.updatedSeq
            contentHash = item.contentHash
            displayText = item.displayText
            contentKind = item.raw["content"]?["kind"]?.stringValue
            parentItemID = TimelineText.first(item.raw["content"]?["parentItemId"])
            nativeMessageID = TimelineText.first(item.source["nativeMessageId"])
            sourceItemID = TimelineText.first(item.source["itemId"])
            contentDeferred = item.isDeferred
        }
    }

    private var profile: CodeRuntimeProfile?
    private var cwd: String?
    private var interactionTargets: Set<String> = []
    /// The subset of `interactionTargets` that still needs a standalone row
    /// (non-blocking, inline cards). Session-blocking cards are docked, so
    /// their rows merge into the running step group (pp 2026-11-16).
    private var standaloneTargets: Set<String> = []
    private var rows: [V2TimelineItem] = []
    private var fingerprints: [RowFingerprint] = []
    private var units: [TimelineChatUnit] = []
    /// row id → index of the unit that renders it. Sub-agent children and the
    /// loser of a duplicate id are absent, exactly as in the grouping pass.
    private var rowUnitIndex: [String: Int] = [:]
    private var hasInput = false
    /// How many leading units of the last returned array were carried over
    /// unchanged from the previous call: `unitIndex` on an incremental merge,
    /// the whole array when the input was identical, `0` after a rebuild.
    ///
    /// The prefix is literally the previous array's prefix, so a caller that
    /// built per-unit values last time may reuse them — this is what lets the
    /// adapter skip `CodeMessageBuilder.rows` for unchanged messages.
    private(set) var reusableUnitCount = 0

    /// Ids of the last input, kept only while that input had no duplicate
    /// ids; the frozen-prefix path updates it in place.
    private var inputIDs: Set<String> = []
    /// Whether the last input arrived already in wire order (so `rows` is the
    /// input itself and a caller's frozen prefix indexes it directly).
    private var inputWasSorted = false
    private var inputHadDuplicates = false
    /// How many leading rows the last call took from the frozen-prefix hint
    /// without fingerprinting them; `0` when it scanned the whole input.
    /// Diagnostics and tests only.
    private(set) var lastFrozenRows = 0

    /// Whether a previous call fed this cache. A cache handed to a new
    /// adapter (`TimelineChatGroupingCacheStore`) is "seeded" when true.
    var hasPriorInput: Bool { hasInput }

    /// Row count of the previous call's input (diagnostics and tests).
    var priorRowCount: Int { rows.count }

    /// - Parameter frozenPrefix: the caller's promise that
    ///   `items[0..<frozenPrefix]` is exactly the previous call's
    ///   `items[0..<frozenPrefix]` (same values, same order). The adapter
    ///   proves it with `TimelineRowPrefixTracker`. Those rows are not
    ///   fingerprinted, sort-checked or id-checked again, so a stream tick on
    ///   a 3,000-row window only pays for its changed tail. The result is the
    ///   same as without the hint; a hint the cache cannot use (the previous
    ///   input was unsorted or had duplicates) falls back to the full scan.
    mutating func units(items: [V2TimelineItem],
                        profile: CodeRuntimeProfile,
                        interactionTargets: Set<String>,
                        standaloneTargets: Set<String>? = nil,
                        cwd: String? = nil,
                        frozenPrefix: Int = 0) -> [TimelineChatUnit] {
        let standalone = standaloneTargets ?? interactionTargets
        let inputsMatch = hasInput
            && self.profile == profile
            && self.cwd == cwd
            && self.interactionTargets == interactionTargets
            && self.standaloneTargets == standalone
        let frozen = min(frozenPrefix, items.count, rows.count)
        if inputsMatch, frozen > 0, inputWasSorted, !inputHadDuplicates,
           let result = frozenPrefixUnits(items: items, frozen: frozen,
                                          profile: profile,
                                          interactionTargets: interactionTargets,
                                          standaloneTargets: standalone, cwd: cwd) {
            return result
        }
        lastFrozenRows = 0
        // The repository keeps the window in wire order. A stream tick appends
        // or rewrites the tail, so the input is already sorted in the common
        // case; a monotonic scan is cheaper than sorting ~1,700 rows on every
        // refresh.
        var alreadySorted = true
        if items.count > 1 {
            for index in 1..<items.count where TimelineChatGrouping.wireOrder(items[index], items[index - 1]) {
                alreadySorted = false
                break
            }
        }
        let sorted = alreadySorted ? items : items.sorted(by: TimelineChatGrouping.wireOrder)
        var fingerprints: [RowFingerprint] = []
        fingerprints.reserveCapacity(sorted.count)
        var seen = Set<String>()
        seen.reserveCapacity(sorted.count)
        var hasDuplicates = false
        for item in sorted {
            fingerprints.append(RowFingerprint(item))
            if !seen.insert(item.id).inserted { hasDuplicates = true }
        }
        inputWasSorted = alreadySorted
        inputHadDuplicates = hasDuplicates
        inputIDs = hasDuplicates ? [] : seen
        // Duplicate ids keep the first occurrence. Reusing a prefix would hide
        // whether the prefix already consumed the id, so duplicates rebuild.
        guard inputsMatch, !hasDuplicates else {
            return rebuild(sorted, fingerprints: fingerprints,
                           profile: profile, interactionTargets: interactionTargets,
                           standaloneTargets: standalone, cwd: cwd)
        }
        let old = self.fingerprints
        let common = min(old.count, fingerprints.count)
        var firstDiff = 0
        while firstDiff < common, old[firstDiff] == fingerprints[firstDiff] {
            firstDiff += 1
        }
        return merge(sorted: sorted, fingerprints: fingerprints, firstDiff: firstDiff,
                     profile: profile, interactionTargets: interactionTargets,
                     standaloneTargets: standalone, cwd: cwd)
    }

    /// The frozen-prefix path: only `items[frozen...]` is fingerprinted and
    /// checked. Returns nil when the tail breaks an assumption the prefix
    /// relies on (out of wire order, a duplicate id); the caller then runs
    /// the full scan, which handles both.
    private mutating func frozenPrefixUnits(items: [V2TimelineItem],
                                            frozen: Int,
                                            profile: CodeRuntimeProfile,
                                            interactionTargets: Set<String>,
                                            standaloneTargets: Set<String>,
                                            cwd: String?) -> [TimelineChatUnit]? {
        // The previous input was sorted, so its first `frozen` rows (equal to
        // these) are; only the tail and its boundary need the order check.
        let checkFrom = max(frozen, 1)
        if checkFrom < items.count {
            for index in checkFrom..<items.count
            where TimelineChatGrouping.wireOrder(items[index], items[index - 1]) {
                return nil
            }
        }
        // Id set: drop the previous tail's ids, add the new tail's. The
        // previous input had no duplicates, so every dropped id belonged to
        // the tail alone. Mutated in place (moved out first) so the
        // 3,000-entry set is never copied.
        var ids = Set<String>()
        swap(&ids, &inputIDs)
        for index in frozen..<rows.count { ids.remove(rows[index].id) }
        for index in frozen..<items.count where !ids.insert(items[index].id).inserted {
            // A duplicate: the full scan rebuilds and resets the id set.
            return nil
        }
        var tail: [RowFingerprint] = []
        tail.reserveCapacity(items.count - frozen)
        for index in frozen..<items.count { tail.append(RowFingerprint(items[index])) }
        var firstDiff = frozen
        while firstDiff - frozen < tail.count, firstDiff < fingerprints.count,
              fingerprints[firstDiff] == tail[firstDiff - frozen] {
            firstDiff += 1
        }
        var nextFingerprints: [RowFingerprint] = []
        swap(&nextFingerprints, &self.fingerprints)
        nextFingerprints.removeSubrange(frozen...)
        nextFingerprints.append(contentsOf: tail)
        inputIDs = ids
        inputWasSorted = true
        inputHadDuplicates = false
        lastFrozenRows = frozen
        return merge(sorted: items, fingerprints: nextFingerprints, firstDiff: firstDiff,
                     profile: profile, interactionTargets: interactionTargets,
                     standaloneTargets: standaloneTargets, cwd: cwd)
    }

    /// Re-groups from the unit that holds the first changed row. `self.rows`
    /// and `self.fingerprints` must still describe the previous input (the
    /// frozen path has moved `fingerprints` out; it only reads `rows`).
    private mutating func merge(sorted: [V2TimelineItem],
                                fingerprints: [RowFingerprint],
                                firstDiff: Int,
                                profile: CodeRuntimeProfile,
                                interactionTargets: Set<String>,
                                standaloneTargets standalone: Set<String>,
                                cwd: String?) -> [TimelineChatUnit] {
        if firstDiff == rows.count, firstDiff == fingerprints.count {
            // Same input, new array: keep the units, refresh the stored copy.
            self.rows = sorted
            self.fingerprints = fingerprints
            reusableUnitCount = units.count
            return self.units
        }
        // The changed row can merge into the unit before it (a new tool row
        // extends a step group, a new body row extends a message), so rebuild
        // from the unit that renders the first unchanged predecessor. Without
        // a predecessor (change at the head) or a boundary row that still
        // exists in the new input, rebuild everything.
        guard firstDiff > 0,
              let unitIndex = unitIndex(beforeOldRow: firstDiff),
              let boundaryID = units[unitIndex].rowIDs.first,
              let start = sorted.firstIndex(where: { $0.id == boundaryID }) else {
            return rebuild(sorted, fingerprints: fingerprints,
                           profile: profile, interactionTargets: interactionTargets,
                           standaloneTargets: standalone, cwd: cwd)
        }
        // The grouping pass carries the declared turn across rows and flushes
        // on a change; a suffix pass cannot rediscover the turns that were
        // declared before `start`, so seed the cursor. Without it the first
        // turn declaration inside the tail looks like the initial one and the
        // step/message it should close stays merged (the differential test
        // caught exactly that: `msg(m4)` gained the next turn's rows).
        let tailUnits = TimelineChatGrouping.units(
            items: Array(sorted[start...]),
            profile: profile,
            interactionTargets: interactionTargets,
            standaloneTargets: standalone,
            cwd: cwd,
            startingTurnID: TimelineChatGrouping.turnContext(
                before: start, in: sorted, interactionTargets: interactionTargets))
        // Only the replaced tail moves in the row→unit index. Rebuilding the
        // whole index here walked all ~1,700 rows on every stream tick.
        // Moved out, not copied: a `var` copy of the stored dictionary
        // duplicated all ~3,000 entries on the first mutation.
        let removedUnits = units[unitIndex...]
        var nextRowUnitIndex: [String: Int] = [:]
        swap(&nextRowUnitIndex, &rowUnitIndex)
        for (offset, unit) in removedUnits.enumerated() {
            let removedIndex = unitIndex + offset
            for rowID in unit.rowIDs where nextRowUnitIndex[rowID] == removedIndex {
                nextRowUnitIndex.removeValue(forKey: rowID)
            }
        }
        let merged = Array(units[0..<unitIndex]) + tailUnits
        for (offset, unit) in tailUnits.enumerated() {
            let newIndex = unitIndex + offset
            for rowID in unit.rowIDs where nextRowUnitIndex[rowID] == nil {
                nextRowUnitIndex[rowID] = newIndex
            }
        }
        self.rows = sorted
        self.fingerprints = fingerprints
        self.units = merged
        self.rowUnitIndex = nextRowUnitIndex
        reusableUnitCount = unitIndex
        return merged
    }

    /// The unit that renders the row just before `rowIndex` in the previous
    /// input. Rows the grouping dropped (sub-agent children, duplicate losers)
    /// are skipped so the boundary still names a real unit.
    private func unitIndex(beforeOldRow rowIndex: Int) -> Int? {
        var probe = rowIndex - 1
        while probe >= 0 {
            if let unit = rowUnitIndex[rows[probe].id] { return unit }
            probe -= 1
        }
        return nil
    }

    private mutating func rebuild(_ sorted: [V2TimelineItem],
                                  fingerprints: [RowFingerprint],
                                  profile: CodeRuntimeProfile,
                                  interactionTargets: Set<String>,
                                  standaloneTargets: Set<String>,
                                  cwd: String?) -> [TimelineChatUnit] {
        let rebuilt = TimelineChatGrouping.units(
            items: sorted, profile: profile,
            interactionTargets: interactionTargets,
            standaloneTargets: standaloneTargets, cwd: cwd)
        self.profile = profile
        self.cwd = cwd
        self.interactionTargets = interactionTargets
        self.standaloneTargets = standaloneTargets
        self.rows = sorted
        self.fingerprints = fingerprints
        self.units = rebuilt
        self.hasInput = true
        self.reusableUnitCount = 0
        rebuildRowUnitIndex()
        return rebuilt
    }

    private mutating func rebuildRowUnitIndex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(rows.count)
        for (unitIndex, unit) in units.enumerated() {
            for rowID in unit.rowIDs where index[rowID] == nil {
                index[rowID] = unitIndex
            }
        }
        rowUnitIndex = index
    }
}
