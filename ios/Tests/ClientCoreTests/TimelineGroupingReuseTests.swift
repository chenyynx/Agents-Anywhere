import Foundation
import Testing
@testable import ClientCore

/// The 2026-12-06 cached-open change (b2036): a reopened session's adapter
/// takes over the grouping cache its previous adapter left in
/// `TimelineChatGroupingCacheStore`, and `timeline.reload.cost` keeps the
/// stage split of the reload that actually built the window
/// (`TimelineReloadCostTurn`).
///
/// Reuse must be proven by the rows' values: the new adapter's row models are
/// new objects, so its first call promises no frozen prefix and the cache
/// compares every row. These tests hand the cache a *rebuilt* window (new
/// `V2TimelineItem` values decoded from the same specs, as a new
/// `SessionChatModel` would) and check that an identical window reuses every
/// unit, a changed one reuses only the untouched prefix, and the result is
/// always the full grouping.
@MainActor
struct TimelineGroupingReuseTests {

    // MARK: - Reuse across adapters

    @Test func reopenWithAnIdenticalWindowReusesEveryUnit() throws {
        let store = TimelineChatGroupingCacheStore(capacity: 3)
        let firstAdapter = NSObject()
        let first = store.checkout(sessionID: "s1", owner: firstAdapter)
        let specs = (0..<120).map { ReuseSpec(index: $0) }
        let before = first.cache.units(items: try specs.map(reuseItem), profile: .generic,
                                       interactionTargets: [], cwd: nil)

        let secondAdapter = NSObject()
        let second = store.checkout(sessionID: "s1", owner: secondAdapter)
        let sameLease = second === first
        let seeded = second.cache.hasPriorInput
        let ownedByNew = second.isOwned(by: secondAdapter)
        let ownedByOld = first.isOwned(by: firstAdapter)
        #expect(sameLease)
        #expect(seeded)
        #expect(ownedByNew)
        #expect(!ownedByOld)

        // A new model decodes the same rows again: equal values, new arrays.
        let reopened = try specs.map(reuseItem)
        let after = second.cache.units(items: reopened, profile: .generic,
                                       interactionTargets: [], cwd: nil, frozenPrefix: 0)
        let reused = second.cache.reusableUnitCount
        let frozenRows = second.cache.lastFrozenRows
        let full = TimelineChatGrouping.units(items: reopened, profile: .generic,
                                              interactionTargets: [], cwd: nil)
        #expect(after == full)
        #expect(after == before)
        #expect(reused == after.count)
        #expect(frozenRows == 0)
    }

    /// Every way the reopened window can differ from the one the previous
    /// adapter grouped: reuse stops at the first changed row (or is zero),
    /// the advertised prefix is the previous result's prefix, and the units
    /// equal the full grouping.
    @Test func reopenWithAChangedWindowReusesOnlyTheProvenPrefix() throws {
        let base = (0..<90).map { ReuseSpec(index: $0) }
        var edited = base
        edited[60].text += " edited"
        edited[60].revision += 1
        var editedHead = base
        editedHead[0].text += " edited"
        editedHead[0].revision += 1
        var deleted = base
        deleted.remove(at: 40)
        // A history page: older rows in front of the old window.
        let prepended = (0..<30).map { ReuseSpec(index: $0, order: $0 - 30, idPrefix: "old") } + base
        // A row turns into a deferred summary stub (same revision and hash).
        var deferred = base
        deferred[70].deferred = true
        let cases: [(name: String, specs: [ReuseSpec], targets: Set<String>, expectsReuse: Bool)] = [
            ("edit", edited, [], true),
            ("editHead", editedHead, [], false),
            ("delete", deleted, [], true),
            ("prepend", prepended, [], false),
            ("deferred", deferred, [], true),
            ("targets", base, ["r10"], false),
        ]
        for testCase in cases {
            let store = TimelineChatGroupingCacheStore(capacity: 2)
            let old = store.checkout(sessionID: "s", owner: NSObject())
            let before = old.cache.units(items: try base.map(reuseItem), profile: .generic,
                                         interactionTargets: [], cwd: nil)
            let owner = NSObject()
            let lease = store.checkout(sessionID: "s", owner: owner)
            let items = try testCase.specs.map(reuseItem)
            let after = lease.cache.units(items: items, profile: .generic,
                                          interactionTargets: testCase.targets, cwd: nil,
                                          frozenPrefix: 0)
            let reused = lease.cache.reusableUnitCount
            let full = TimelineChatGrouping.units(items: items, profile: .generic,
                                                  interactionTargets: testCase.targets, cwd: nil)
            let name = testCase.name
            let expectsReuse = testCase.expectsReuse
            let reusedPrefix = Array(after.prefix(reused))
            let previousPrefix = Array(before.prefix(reused))
            #expect(after == full, "\(name)")
            #expect(reused < after.count, "\(name)")
            #expect(reusedPrefix == previousPrefix, "\(name)")
            if expectsReuse {
                #expect(reused > 0, "\(name)")
            } else {
                #expect(reused == 0, "\(name)")
            }
        }
    }

    /// A stale frozen-prefix hint must not leak across owners: an adapter
    /// that lost its lease continues on a fresh cache, and a fresh cache
    /// ignores any hint (it has no previous input to be a prefix of).
    @Test func aFreshCacheIgnoresAFrozenPrefixHint() throws {
        var specs = (0..<40).map { ReuseSpec(index: $0) }
        specs[5].text += " changed"
        specs[5].revision += 1
        var cache = TimelineChatGroupingCache()
        let items = try specs.map(reuseItem)
        // The hint claims 40 frozen rows; the cache must not believe it.
        let units = cache.units(items: items, profile: .generic,
                                interactionTargets: [], cwd: nil, frozenPrefix: 40)
        let frozen = cache.lastFrozenRows
        let reused = cache.reusableUnitCount
        let full = TimelineChatGrouping.units(items: items, profile: .generic,
                                              interactionTargets: [], cwd: nil)
        #expect(units == full)
        #expect(frozen == 0)
        #expect(reused == 0)
    }

    @Test func aNewSessionStartsEmptyAndAReleasedOwnerLeavesTheLeaseStored() throws {
        let store = TimelineChatGroupingCacheStore(capacity: 3)
        var owner: NSObject? = NSObject()
        let lease = store.checkout(sessionID: "a", owner: owner ?? NSObject())
        let items = try (0..<10).map { try reuseItem(ReuseSpec(index: $0)) }
        _ = lease.cache.units(items: items, profile: .generic, interactionTargets: [], cwd: nil)
        let other = store.checkout(sessionID: "b", owner: NSObject())
        let otherSeeded = other.cache.hasPriorInput
        #expect(!otherSeeded)

        // The adapter went away: the lease stays in the store with its input.
        owner = nil
        let nextOwner = NSObject()
        let next = store.checkout(sessionID: "a", owner: nextOwner)
        let sameLease = next === lease
        let seeded = next.cache.hasPriorInput
        let rows = next.cache.priorRowCount
        let released = owner == nil
        #expect(released)
        #expect(sameLease)
        #expect(seeded)
        #expect(rows == 10)
    }

    // MARK: - Bound

    @Test func theStoreKeepsOnlyTheMostRecentSessions() throws {
        let store = TimelineChatGroupingCacheStore(capacity: 2)
        let firstOwner = NSObject()
        let first = store.checkout(sessionID: "s1", owner: firstOwner)
        let items = try (0..<5).map { try reuseItem(ReuseSpec(index: $0)) }
        _ = first.cache.units(items: items, profile: .generic, interactionTargets: [], cwd: nil)
        _ = store.checkout(sessionID: "s2", owner: NSObject())
        _ = store.checkout(sessionID: "s3", owner: NSObject())
        let afterThree = store.sessionIDs
        let count = store.count
        #expect(afterThree == ["s2", "s3"])
        #expect(count == 2)

        // A checkout is a use: s2 survives the next insertion, s3 does not.
        _ = store.checkout(sessionID: "s2", owner: NSObject())
        _ = store.checkout(sessionID: "s4", owner: NSObject())
        let afterTouch = store.sessionIDs
        #expect(afterTouch == ["s2", "s4"])

        // The evicted session comes back empty, not with its old input …
        let again = store.checkout(sessionID: "s1", owner: NSObject())
        let seeded = again.cache.hasPriorInput
        let isOld = again === first
        #expect(!seeded)
        #expect(!isOld)
        // … while the adapter that still holds the evicted lease keeps it.
        let stillHasInput = first.cache.hasPriorInput
        let stillOwned = first.isOwned(by: firstOwner)
        #expect(stillHasInput)
        #expect(stillOwned)

        store.removeAll()
        let cleared = store.count
        #expect(cleared == 0)
    }

    @Test func theLRUEvictsTheLeastRecentlyUsedKey() {
        var lru = TimelineSessionLRU<Int>(capacity: 3)
        for (index, key) in ["a", "b", "c"].enumerated() { lru.insert(index, for: key) }
        let touched = lru.value(for: "a")
        #expect(touched == 0)
        let evicted = lru.insert(3, for: "d")
        let keys = lru.keys
        let count = lru.count
        let missing = lru.value(for: "b")
        #expect(evicted == [1])
        #expect(keys == ["c", "a", "d"])
        #expect(count == 3)
        #expect(missing == nil)

        // Replacing a key neither grows the map nor evicts.
        let replaced = lru.insert(9, for: "c")
        let replacedValue = lru.value(for: "c")
        let countAfterReplace = lru.count
        #expect(replaced.isEmpty)
        #expect(replacedValue == 9)
        #expect(countAfterReplace == 3)

        let removed = lru.removeValue(for: "a")
        let keysAfterRemove = lru.keys
        #expect(removed == 0)
        #expect(keysAfterRemove == ["d", "c"])

        let floor = TimelineSessionLRU<Int>(capacity: 0).capacity
        #expect(floor == 1)
    }

    /// Direction only (debug-build timings vary): on a window the size of the
    /// b2036 session, taking over a seeded cache with an unchanged window is
    /// cheaper than grouping it from scratch, and returns the same units.
    @Test func aSeededReopenOnALongWindowSkipsTheRegroup() throws {
        let specs = (0..<3_000).map { ReuseSpec(index: $0) }
        let original = try specs.map(reuseItem)
        let reopened = try specs.map(reuseItem)
        var coldSeconds = 0.0
        var seededSeconds = 0.0
        let rounds = 3
        for _ in 0..<rounds {
            let store = TimelineChatGroupingCacheStore(capacity: 1)
            let old = store.checkout(sessionID: "long", owner: NSObject())
            _ = old.cache.units(items: original, profile: .generic,
                                interactionTargets: [], cwd: nil)

            var cold = TimelineChatGroupingCache()
            var start = ProcessInfo.processInfo.systemUptime
            let coldUnits = cold.units(items: reopened, profile: .generic,
                                       interactionTargets: [], cwd: nil)
            coldSeconds += ProcessInfo.processInfo.systemUptime - start

            let lease = store.checkout(sessionID: "long", owner: NSObject())
            start = ProcessInfo.processInfo.systemUptime
            let seededUnits = lease.cache.units(items: reopened, profile: .generic,
                                                interactionTargets: [], cwd: nil,
                                                frozenPrefix: 0)
            seededSeconds += ProcessInfo.processInfo.systemUptime - start
            let reused = lease.cache.reusableUnitCount
            let unitCount = seededUnits.count
            #expect(seededUnits == coldUnits)
            #expect(reused == unitCount)
        }
        print(String(format: "seeded-reopen bench rows=%d cold=%.2fms seeded=%.2fms",
                     specs.count, coldSeconds * 1000 / Double(rounds),
                     seededSeconds * 1000 / Double(rounds)))
        #expect(seededSeconds < coldSeconds)
    }

    // MARK: - timeline.reload.cost merge

    /// The b2036 cached-open turn: an empty-pane reload, the 3,000-row build,
    /// then a re-read that ran no refresh. The line must carry the build's
    /// split and say so.
    @Test func theMergedLineCarriesTheSplitOfTheReloadThatBuiltTheWindow() {
        var turn = TimelineReloadCostTurn(
            fields: ["items": "2", "refreshMs": "1.0", "parked": "1"],
            stages: ["rows": "0", "groupMs": "0.0", "buildMs": "0.0"],
            milliseconds: 1.0)
        turn.add(fields: ["items": "633", "refreshMs": "30.1"],
                 stages: ["rows": "3000", "groupMs": "15.9", "buildMs": "1.9"],
                 milliseconds: 37.0)
        turn.add(fields: ["items": "633", "refreshMs": "0.1", "noop": "1"],
                 stages: nil, milliseconds: 1.5)
        let detail = turn.detail
        let count = turn.count
        #expect(count == 3)
        #expect(detail["items"] == "2")
        #expect(detail["refreshMs"] == "1.0")
        #expect(detail["parked"] == "1")
        #expect(detail["noop"] == nil)
        #expect(detail["r.rows"] == "3000")
        #expect(detail["r.groupMs"] == "15.9")
        #expect(detail["r.buildMs"] == "1.9")
        #expect(detail["r.from"] == "2")
        #expect(detail["reloads"] == "3")
        #expect(detail["moreMs"] == "38.5")
        #expect(detail["reloadRows"] == "0,3000,-")
        #expect(detail["reloadMs"] == "1.0,37.0,1.5")
    }

    @Test func equalRowCountsKeepTheMostExpensiveReload() {
        var turn = TimelineReloadCostTurn(fields: ["items": "10"],
                                          stages: ["rows": "50", "groupMs": "1.0"],
                                          milliseconds: 4.0)
        turn.add(fields: ["items": "10"], stages: ["rows": "50", "groupMs": "9.0"],
                 milliseconds: 12.0)
        turn.add(fields: ["items": "10"], stages: ["rows": "50", "groupMs": "2.0"],
                 milliseconds: 6.0)
        let detail = turn.detail
        #expect(detail["r.groupMs"] == "9.0")
        #expect(detail["r.from"] == "2")
    }

    @Test func aSingleReloadKeepsTheOldShape() {
        let turn = TimelineReloadCostTurn(fields: ["items": "4", "applyMs": "2.6"],
                                          stages: ["rows": "5", "groupMs": "0.2"],
                                          milliseconds: 3.0,
                                          apply: ["ms": "2.5", "measureMs": "1.0", "path": "fast"])
        let detail = turn.detail
        #expect(detail["r.rows"] == "5")
        #expect(detail["a.path"] == "fast")
        #expect(detail["a.measureMs"] == "1.0")
        #expect(detail["reloads"] == nil)
        #expect(detail["moreMs"] == nil)
        #expect(detail["r.from"] == nil)
        #expect(detail["a.from"] == nil)
        #expect(detail["reloadRows"] == nil)
    }

    @Test func reloadsWithoutStagesAddNoStageKeys() {
        var turn = TimelineReloadCostTurn(fields: ["items": "3"], stages: nil, milliseconds: 0.5)
        turn.add(fields: ["items": "3"], stages: nil, milliseconds: 0.5)
        let detail = turn.detail
        let stageKeys = detail.keys.filter { $0.hasPrefix("r.") }
        #expect(stageKeys.isEmpty)
        #expect(detail["reloadRows"] == "-,-")
        #expect(detail["reloads"] == "2")
    }

    @Test func theApplySplitComesFromTheCostliestApply() {
        var turn = TimelineReloadCostTurn(fields: ["items": "2"], stages: nil, milliseconds: 1.0,
                                          apply: nil)
        turn.add(fields: ["items": "12"], stages: nil, milliseconds: 20.0,
                 apply: ["ms": "14.0", "path": "snapshot.structure"])
        turn.add(fields: ["items": "12"], stages: nil, milliseconds: 5.0,
                 apply: ["ms": "3.0", "path": "fast"])
        let detail = turn.detail
        #expect(detail["a.path"] == "snapshot.structure")
        #expect(detail["a.from"] == "2")
    }

    @Test func theTrailIsBounded() {
        var turn = TimelineReloadCostTurn(fields: [:], stages: ["rows": "1"], milliseconds: 1)
        for _ in 1..<12 {
            turn.add(fields: [:], stages: ["rows": "1"], milliseconds: 1)
        }
        let detail = turn.detail
        let rows = detail["reloadRows"] ?? ""
        let entries = rows.split(separator: ",")
        let limit = TimelineReloadCostTurn.trailLimit
        #expect(detail["reloads"] == "12")
        #expect(entries.count == limit + 1)
        #expect(rows.hasSuffix(",…"))
        #expect(detail["r.from"] == "1")
    }
}

// MARK: - Fixtures

private struct ReuseSpec {
    var id: String
    var order: Int
    var kind: Int
    var text: String
    var turn: String
    var revision = 1
    var deferred = false

    init(index: Int, order: Int? = nil, idPrefix: String = "r") {
        id = "\(idPrefix)\(index)"
        self.order = order ?? index
        kind = index % 6
        text = "line \(index)"
        turn = "\(idPrefix)t\(index / 6)"
    }
}

/// user, reasoning, tool, tool, assistant, assistant — one turn per six rows.
private func reuseItem(_ spec: ReuseSpec) throws -> V2TimelineItem {
    var content: [String: JSONValue] = ["text": .string(spec.text)]
    var type = "message"
    var role: String? = "assistant"
    var native: String?
    switch spec.kind {
    case 0:
        role = "user"
        native = "m-\(spec.turn)-u"
    case 1:
        type = "reasoning"
        role = nil
    case 2, 3:
        type = "tool"
        role = nil
        content["name"] = .string("Bash")
        content["kind"] = .string("tool")
    default:
        native = "m-\(spec.turn)-a"
    }
    if spec.deferred { content["deferred"] = .bool(true) }
    var source: [String: JSONValue] = [
        "itemId": .string("src-\(spec.id)"),
        "turnId": .string(spec.turn),
    ]
    if let native { source["nativeMessageId"] = .string(native) }
    var json: [String: JSONValue] = [
        "id": .string(spec.id),
        "sessionId": .string("s"),
        "type": .string(type),
        "status": .string("done"),
        "content": .object(content),
        "source": .object(source),
        "orderSeq": .number(Double(spec.order)),
        "revision": .number(Double(spec.revision)),
        "updatedSeq": .number(Double(spec.order * 10 + spec.revision)),
        "contentHash": .string("\(spec.text)-\(spec.revision)"),
    ]
    if let role { json["role"] = .string(role) }
    return try V2TimelineItem(json: .object(json))
}
