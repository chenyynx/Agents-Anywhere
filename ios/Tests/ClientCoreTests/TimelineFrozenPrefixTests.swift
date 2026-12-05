import Foundation
import Testing
@testable import ClientCore

/// Package 1 of the 2026-12-06 timeline plan: finished rows are "frozen".
///
/// The adapter proves which leading rows did not change
/// (`TimelineRowPrefixTracker`), the grouping cache skips them
/// (`frozenPrefix`), and the per-row probes are cached on the row model
/// (`scanFacts`). Each of these must be invisible in the result: the tests
/// compare against the full computation on random windows and mutations.
@MainActor
struct TimelineFrozenPrefixTests {

    // MARK: - Grouping cache with a frozen prefix

    /// Any truthful frozen prefix (0 up to the longest equal prefix) must give
    /// exactly the units of the full grouping, and the reusable prefix the
    /// cache advertises must still be the previous result's prefix.
    @Test func frozenPrefixMatchesTheFullGrouping() throws {
        var rng = FrozenSeededGenerator(seed: 0xF00D_2026)
        var cache = TimelineChatGroupingCache()
        var previousItems: [V2TimelineItem] = []
        var previousReturned: [TimelineChatUnit] = []
        var usedFrozenPath = 0
        for _ in 0..<30 {
            var specs = randomSpecs(count: Int.random(in: 0...40, using: &rng), rng: &rng)
            var targets: Set<String> = []
            for _ in 0..<25 {
                let items = try specs.map(makeItem)
                var equalPrefix = 0
                while equalPrefix < min(items.count, previousItems.count),
                      items[equalPrefix] == previousItems[equalPrefix] {
                    equalPrefix += 1
                }
                // Sometimes promise less than is true: the adapter's tracker
                // can (a row object replaced with an equal value).
                let promised = Bool.random(using: &rng)
                    ? equalPrefix
                    : Int.random(in: 0...max(equalPrefix, 0), using: &rng)
                let incremental = cache.units(items: items, profile: .generic,
                                              interactionTargets: targets,
                                              cwd: nil, frozenPrefix: promised)
                if cache.lastFrozenRows > 0 { usedFrozenPath += 1 }
                if cache.reusableUnitCount > 0 {
                    #expect(Array(incremental.prefix(cache.reusableUnitCount))
                            == Array(previousReturned.prefix(cache.reusableUnitCount)))
                }
                let full = TimelineChatGrouping.units(items: items, profile: .generic,
                                                      interactionTargets: targets, cwd: nil)
                #expect(incremental == full)
                previousItems = items
                previousReturned = incremental
                mutate(&specs, targets: &targets, rng: &rng)
            }
        }
        // The random walk must actually exercise the new path.
        #expect(usedFrozenPath > 50)
    }

    /// A duplicate id appearing in the tail must not slip through the
    /// frozen path (it would hide which occurrence the prefix consumed).
    @Test func duplicateInTheTailFallsBackToTheFullScan() throws {
        var cache = TimelineChatGroupingCache()
        let base = try (0..<10).map { try makeItem(spec(index: $0)) }
        _ = cache.units(items: base, profile: .generic, interactionTargets: [], cwd: nil)
        var withDuplicate = base
        withDuplicate.append(try makeItem(spec(index: 3, order: 10)))
        let incremental = cache.units(items: withDuplicate, profile: .generic,
                                      interactionTargets: [], cwd: nil, frozenPrefix: 10)
        #expect(cache.lastFrozenRows == 0)
        #expect(incremental == TimelineChatGrouping.units(items: withDuplicate, profile: .generic,
                                                          interactionTargets: [], cwd: nil))
        // And the cache recovers once the duplicate is gone.
        var grown = base
        grown.append(try makeItem(spec(index: 11, order: 11)))
        let next = cache.units(items: grown, profile: .generic,
                               interactionTargets: [], cwd: nil, frozenPrefix: 10)
        #expect(next == TimelineChatGrouping.units(items: grown, profile: .generic,
                                                   interactionTargets: [], cwd: nil))
    }

    /// A tail that arrives out of wire order cannot use the hint (the cache
    /// would have to sort); it falls back and still matches.
    @Test func unsortedTailFallsBackToTheFullScan() throws {
        var cache = TimelineChatGroupingCache()
        let base = try (0..<6).map { try makeItem(spec(index: $0)) }
        _ = cache.units(items: base, profile: .generic, interactionTargets: [], cwd: nil)
        var shuffled = base
        shuffled.append(try makeItem(spec(index: 9, order: 2)))
        let incremental = cache.units(items: shuffled, profile: .generic,
                                      interactionTargets: [], cwd: nil, frozenPrefix: 6)
        #expect(cache.lastFrozenRows == 0)
        #expect(incremental == TimelineChatGrouping.units(items: shuffled, profile: .generic,
                                                          interactionTargets: [], cwd: nil))
    }

    /// The point of the change, on a window the size of the b2035 device
    /// session (3,000+ rows): a stream tick that rewrites the last row must
    /// take the frozen path and cost less than re-fingerprinting the window.
    /// Debug-build timings, printed for the CI log; the assertion is only the
    /// direction, not a number.
    @Test func streamTickOnALongWindowOnlyPaysForTheTail() throws {
        let rowCount = 3_200
        var specs = (0..<rowCount).map { spec(index: $0) }
        var full = TimelineChatGroupingCache()
        var frozen = TimelineChatGroupingCache()
        var items = try specs.map(makeItem)
        _ = full.units(items: items, profile: .generic, interactionTargets: [], cwd: nil)
        _ = frozen.units(items: items, profile: .generic, interactionTargets: [], cwd: nil)
        var fullSeconds = 0.0
        var frozenSeconds = 0.0
        let ticks = 40
        for tick in 0..<ticks {
            specs[rowCount - 1].text += " token\(tick)"
            specs[rowCount - 1].revision += 1
            items[rowCount - 1] = try makeItem(specs[rowCount - 1])

            var start = ProcessInfo.processInfo.systemUptime
            let fullUnits = full.units(items: items, profile: .generic,
                                       interactionTargets: [], cwd: nil)
            fullSeconds += ProcessInfo.processInfo.systemUptime - start

            start = ProcessInfo.processInfo.systemUptime
            let frozenUnits = frozen.units(items: items, profile: .generic,
                                           interactionTargets: [], cwd: nil,
                                           frozenPrefix: rowCount - 1)
            frozenSeconds += ProcessInfo.processInfo.systemUptime - start

            #expect(frozen.lastFrozenRows == rowCount - 1)
            #expect(frozenUnits == fullUnits)
        }
        print(String(format: "frozen-prefix bench rows=%d ticks=%d full=%.2fms/tick frozen=%.2fms/tick",
                     rowCount, ticks, fullSeconds * 1000 / Double(ticks),
                     frozenSeconds * 1000 / Double(ticks)))
        #expect(frozenSeconds < fullSeconds)
    }

    // MARK: - Row prefix tracker

    @Test func trackerFindsTheFirstChangedRow() throws {
        let rows = try (0..<8).map { ChatTimelineRowModel(try makeItem(spec(index: $0))) }
        var tracker = TimelineRowPrefixTracker()
        #expect(tracker.update(rows) == 0)
        #expect(tracker.update(rows) == 8)

        // A value change on row 5 bumps its version.
        var changed = spec(index: 5)
        changed.text = "edited"
        changed.revision = 2
        rows[5].flush(try makeItem(changed), animate: false, now: 0)
        #expect(tracker.update(rows) == 5)
        #expect(tracker.update(rows) == 8)

        // Flushing an identical value is not a change.
        rows[2].flush(rows[2].snapshot, animate: false, now: 0)
        #expect(tracker.update(rows) == 8)

        // A replaced row object at an index is a change even with an equal
        // value; an append keeps the whole old window frozen.
        var replaced = rows
        replaced[3] = ChatTimelineRowModel(rows[3].snapshot)
        #expect(tracker.update(replaced) == 3)
        let appended = replaced + [ChatTimelineRowModel(try makeItem(spec(index: 8)))]
        #expect(tracker.update(appended) == 8)
        // A shorter window keeps its common prefix.
        #expect(tracker.update(Array(appended.prefix(4))) == 4)
        tracker.reset()
        #expect(tracker.update(appended) == 0)
    }

    // MARK: - Cached scan facts

    /// The cached facts must equal a fresh probe, and must follow the row
    /// when its snapshot changes.
    @Test func scanFactsFollowTheSnapshot() throws {
        var source = spec(index: 0)
        source.kind = .userMessage
        source.clientMessageID = "client-1"
        let row = ChatTimelineRowModel(try makeItem(source))
        #expect(row.scanFacts == TimelineRowScanFacts(row.snapshot))
        #expect(row.scanFacts.userClientMessageID == "client-1")
        #expect(row.scanFacts.startsVisibleTurn)

        source.clientMessageID = "client-2"
        source.revision = 2
        let versionBefore = row.snapshotVersion
        row.flush(try makeItem(source), animate: false, now: 0)
        #expect(row.snapshotVersion != versionBefore)
        #expect(row.scanFacts.userClientMessageID == "client-2")
        #expect(row.scanFacts == TimelineRowScanFacts(row.snapshot))
    }

    /// The footer scan over cached facts is the scan over items.
    @Test func footerScanOverFactsMatchesTheItemScan() throws {
        var rng = FrozenSeededGenerator(seed: 77)
        for _ in 0..<40 {
            var specs = randomSpecs(count: Int.random(in: 0...30, using: &rng), rng: &rng)
            for index in specs.indices where Int.random(in: 0..<4, using: &rng) == 0 {
                specs[index].kind = .tool
                specs[index].runInBackground = Bool.random(using: &rng)
            }
            let items = try specs.map(makeItem)
            let rows = items.map { ChatTimelineRowModel($0) }
            let existing: Set<String> = Set(items.compactMap {
                Int.random(in: 0..<5, using: &rng) == 0 ? $0.id : nil
            })
            let stateSeq = Int.random(in: 0...40, using: &rng)
            let byItems = TimelineTurnActions.footerScan(
                rows: items, existing: existing, stateSeq: stateSeq)
            let byFacts = TimelineTurnActions.footerScan(
                entries: rows.lazy.map { $0.scanFacts.footerEntry(for: $0.snapshot) },
                existing: existing, stateSeq: stateSeq)
            #expect(byItems == byFacts)
        }
    }

    // MARK: - Fixtures

    private enum Kind: CaseIterable {
        case userMessage, assistantMessage, reasoning, tool, marker
    }

    private struct Spec {
        var id: String
        var order: Int
        var kind: Kind
        var text: String
        var turn: String?
        var status: String
        var revision: Int
        var parentItemID: String?
        var nativeMessageID: String?
        var clientMessageID: String?
        var runInBackground = false
    }

    private func spec(index: Int, order: Int? = nil) -> Spec {
        let kinds: [Kind] = [.userMessage, .reasoning, .tool, .tool, .assistantMessage, .assistantMessage]
        let kind = kinds[index % kinds.count]
        return Spec(id: "r\(index)", order: order ?? index, kind: kind,
                    text: "line \(index)", turn: "t\(index / kinds.count)",
                    status: "done", revision: 1, parentItemID: nil,
                    nativeMessageID: kind == .assistantMessage || kind == .userMessage
                        ? "m\(index / kinds.count)-\(kind == .userMessage ? "u" : "a")" : nil,
                    clientMessageID: kind == .userMessage ? "c\(index)" : nil)
    }

    private func randomSpecs(count: Int, rng: inout FrozenSeededGenerator) -> [Spec] {
        var specs: [Spec] = []
        var run = 0
        for index in 0..<count {
            let kind = Kind.allCases.randomElement(using: &rng) ?? .assistantMessage
            if index == 0 || kind == .userMessage { run += 1 }
            specs.append(Spec(
                id: "i\(index)-\(Int.random(in: 0..<1000, using: &rng))",
                order: index, kind: kind, text: "line \(index)",
                turn: Int.random(in: 0..<3, using: &rng) == 0 ? nil : "t\(index / 4)",
                status: Bool.random(using: &rng) ? "running" : "done",
                revision: Int.random(in: 1...3, using: &rng),
                parentItemID: Int.random(in: 0..<8, using: &rng) == 0 ? "p\(index)" : nil,
                nativeMessageID: kind == .assistantMessage || kind == .userMessage ? "m\(run)" : nil,
                clientMessageID: kind == .userMessage ? "c\(index)" : nil))
        }
        return specs
    }

    private func mutate(_ specs: inout [Spec], targets: inout Set<String>,
                        rng: inout FrozenSeededGenerator) {
        switch Int.random(in: 0..<7, using: &rng) {
        case 0, 1:
            // The common case: the tail grows.
            let order = (specs.map(\.order).max() ?? -1) + 1
            specs.append(Spec(
                id: "n\(Int.random(in: 0..<1_000_000, using: &rng))", order: order,
                kind: Kind.allCases.randomElement(using: &rng) ?? .assistantMessage,
                text: "tail", turn: specs.last?.turn, status: "running", revision: 1,
                parentItemID: nil, nativeMessageID: specs.last?.nativeMessageID,
                clientMessageID: nil))
        case 2:
            // A stream tick rewrites the last row.
            guard !specs.isEmpty else { return }
            specs[specs.count - 1].text += " +"
            specs[specs.count - 1].revision += 1
        case 3:
            guard let index = specs.indices.randomElement(using: &rng) else { return }
            specs[index].text += " edit"
            specs[index].revision += 1
            specs[index].status = specs[index].status == "running" ? "done" : "running"
        case 4:
            guard let index = specs.indices.randomElement(using: &rng) else { return }
            specs.remove(at: index)
        case 5:
            guard specs.count >= 2,
                  let first = specs.indices.randomElement(using: &rng),
                  let second = specs.indices.randomElement(using: &rng),
                  first != second else { return }
            let firstOrder = specs[first].order
            let secondOrder = specs[second].order
            specs[first].order = secondOrder
            specs[second].order = firstOrder
        default:
            guard let spec = specs.randomElement(using: &rng) else { return }
            if targets.contains(spec.id) { targets.remove(spec.id) } else { targets.insert(spec.id) }
        }
    }

    private func makeItem(_ spec: Spec) throws -> V2TimelineItem {
        var content: [String: JSONValue] = ["text": .string(spec.text)]
        var type = "message"
        var role: String? = "assistant"
        switch spec.kind {
        case .userMessage:
            role = "user"
        case .assistantMessage:
            break
        case .reasoning:
            type = "reasoning"
            role = nil
        case .tool:
            type = "tool"
            role = nil
            content["name"] = .string("Bash")
            content["kind"] = .string("tool")
            if spec.runInBackground { content["runInBackground"] = .bool(true) }
        case .marker:
            type = "marker"
            role = nil
            content = [:]
        }
        if let parent = spec.parentItemID { content["parentItemId"] = .string(parent) }
        var source: [String: JSONValue] = ["itemId": .string("src-\(spec.id)")]
        if let turn = spec.turn { source["turnId"] = .string(turn) }
        if let native = spec.nativeMessageID { source["nativeMessageId"] = .string(native) }
        if let client = spec.clientMessageID { source["clientMessageId"] = .string(client) }
        var json: [String: JSONValue] = [
            "id": .string(spec.id),
            "sessionId": .string("s"),
            "type": .string(type),
            "status": .string(spec.status),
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
}

private struct FrozenSeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
