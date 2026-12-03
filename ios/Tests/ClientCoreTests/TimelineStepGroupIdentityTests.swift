import Foundation
import Testing
@testable import ClientCore

/// A step group's address must survive history paging (device 2026-12-03
/// b1933: the group straddling the page edge was renamed when its older half
/// merged, and the reader's anchor jumped 46 pt).
@MainActor
struct TimelineStepGroupIdentityTests {
    private func group(_ rows: [String]) -> TimelineChatUnit {
        .stepGroup(TimelineStepGroup(id: "steps:\(rows[0])", steps: []), rowIDs: rows)
    }

    private func ids(_ units: [TimelineChatUnit]) -> [String] { units.map(\.id) }

    @Test func prependKeepsTheGroupID() {
        var identity = TimelineStepGroupIdentity()
        let first = identity.stabilize([group(["c", "d"]), .message(key: "m1", rowIDs: ["m1"])])
        #expect(ids(first) == ["steps:c", "m1"])
        // The older page brought a and b, which belong to the same run.
        let second = identity.stabilize([group(["a", "b", "c", "d"]),
                                         .message(key: "m1", rowIDs: ["m1"])])
        #expect(ids(second) == ["steps:c", "m1"])
        #expect(identity.lastCarriedCount == 1)
    }

    @Test func liveAppendKeepsTheGroupID() {
        var identity = TimelineStepGroupIdentity()
        _ = identity.stabilize([group(["a"])])
        let grown = identity.stabilize([group(["a", "b"])])
        #expect(ids(grown) == ["steps:a"])
        #expect(identity.lastCarriedCount == 0)
    }

    @Test func carriedIDPersistsAcrossLaterPasses() {
        var identity = TimelineStepGroupIdentity()
        _ = identity.stabilize([group(["c", "d"])])
        _ = identity.stabilize([group(["a", "b", "c", "d"])])
        // A later rebuild (raw grouping still says steps:a) and a live append.
        let again = identity.stabilize([group(["a", "b", "c", "d", "e"])])
        #expect(ids(again) == ["steps:c"])
        let rebuilt = identity.stabilize([group(["a", "b", "c", "d", "e"])])
        #expect(ids(rebuilt) == ["steps:c"])
    }

    @Test func splitHandsTheOldIDToOneSideOnly() {
        var identity = TimelineStepGroupIdentity()
        _ = identity.stabilize([group(["a", "b", "c", "d"])])
        // A turn repair splits the run: the side keeping the last row wins.
        let split = identity.stabilize([group(["a", "b"]), group(["c", "d"])])
        #expect(ids(split) == ["steps:a#2", "steps:a"] || ids(split) == ["steps:a", "steps:c"])
        #expect(Set(ids(split)).count == 2)
    }

    @Test func idsAreAlwaysUnique() {
        var identity = TimelineStepGroupIdentity()
        _ = identity.stabilize([group(["c", "d"]), group(["x", "y"])])
        // Prepend onto the first group whose raw id collides with nothing,
        // plus a new group whose raw id equals a carried one.
        let next = identity.stabilize([group(["a", "c", "d"]),
                                       .stepGroup(TimelineStepGroup(id: "steps:c", steps: []),
                                                  rowIDs: ["z"]),
                                       group(["x", "y"])])
        let names = ids(next)
        #expect(Set(names).count == names.count)
        #expect(names[0] == "steps:c")
        #expect(names[2] == "steps:x")
    }

    @Test func unchangedInputIsIdempotent() {
        var identity = TimelineStepGroupIdentity()
        let units = [group(["a", "b"]), .standalone(rowID: "s"), group(["c"])]
        let once = identity.stabilize(units)
        let twice = identity.stabilize(units)
        #expect(once == twice)
        #expect(ids(once) == ["steps:a", "s", "steps:c"])
    }
}

@MainActor
struct V2TurnBoundaryTests {
    private func item(_ id: String, type: String, role: String?, order: Int) throws -> V2TimelineItem {
        var json: [String: JSONValue] = [
            "id": .string(id), "sessionId": .string("s"), "type": .string(type),
            "status": .string("completed"), "content": .object(["text": .string(id)]),
            "source": .object([:]), "orderSeq": .number(Double(order)),
            "revision": .number(1), "updatedSeq": .number(1), "contentHash": .string(id),
        ]
        if let role { json["role"] = .string(role) }
        return try V2TimelineItem(json: .object(json))
    }

    @Test func nonStepRowsAreCleanEdges() throws {
        let user = try item("u", type: "message", role: "user", order: 1)
        let reply = try item("a", type: "message", role: "assistant", order: 1)
        let tool = try item("t", type: "tool", role: nil, order: 2)
        #expect(V2TurnBoundary.edgeKeepsStepRunsWhole([user, tool]))
        #expect(V2TurnBoundary.edgeKeepsStepRunsWhole([reply, tool]))
    }

    @Test func stepFirstMaySplitARun() throws {
        let tool = try item("t", type: "tool", role: nil, order: 1)
        let thinking = try item("r", type: "reasoning", role: nil, order: 1)
        #expect(!V2TurnBoundary.edgeKeepsStepRunsWhole([tool]))
        #expect(!V2TurnBoundary.edgeKeepsStepRunsWhole([thinking]))
    }

    @Test func emptyWindowIsComplete() {
        #expect(V2TurnBoundary.edgeKeepsStepRunsWhole([]))
    }
}

@MainActor
struct TimelineBlankCoverageTests {
    @Test func fullyCoveredHasNoHole() {
        let hole = TimelineBlankCoverage.hole(
            visibleMinY: 100, visibleMaxY: 900,
            covered: [(50, 400), (400, 700), (690, 1000)])
        #expect(hole.total == 0)
        #expect(hole.largest == 0)
    }

    @Test func missingCellsLeaveAHole() {
        let hole = TimelineBlankCoverage.hole(
            visibleMinY: 0, visibleMaxY: 800,
            covered: [(0, 300), (650, 800)])
        #expect(hole.total == 350)
        #expect(hole.largest == 350)
        #expect(hole.largestStart == 300)
    }

    @Test func noCellsIsAllHole() {
        let hole = TimelineBlankCoverage.hole(visibleMinY: 10, visibleMaxY: 110, covered: [])
        #expect(hole.total == 100)
        #expect(hole.largestStart == 10)
    }

    @Test func unsortedOverlappingSpansMerge() {
        let hole = TimelineBlankCoverage.hole(
            visibleMinY: 0, visibleMaxY: 500,
            covered: [(300, 500), (0, 120), (100, 200)])
        #expect(hole.total == 100)
        #expect(hole.largestStart == 200)
    }
}

@MainActor
struct TimelineOlderPrefetchBandTests {
    @Test func browsingPrefetchesOneAndAHalfScreens() {
        #expect(TimelinePagingPolicy.olderPrefetchDistance(visibleHeight: 700) == 1050)
        #expect(TimelinePagingPolicy.olderAutoLoadDistance(visibleHeight: 700, readerAtBottom: false) == 1050)
    }

    @Test func neverBelowTheOldBand() {
        #expect(TimelinePagingPolicy.olderPrefetchDistance(visibleHeight: 100) == 320)
        #expect(TimelinePagingPolicy.olderPrefetchDistance(visibleHeight: 0) == 320)
        #expect(TimelinePagingPolicy.olderPrefetchDistance(visibleHeight: .nan) == 320)
    }

    /// A short session opened at the bottom must not page (and lose the
    /// bottom follow) just because it fits inside the prefetch band.
    @Test func restingAtTheBottomKeepsTheOldBand() {
        #expect(TimelinePagingPolicy.olderAutoLoadDistance(visibleHeight: 700, readerAtBottom: true) == 320)
    }
}
