import Foundation
import Testing
@testable import ClientCore

// pp 2026-12-04 「子代理消息多了会卡」: the detail panel regroups a card's rows
// only when one of them changed. These pin the memo to the uncached rule.

private func child(_ id: String, _ order: Int, seq: Int? = nil,
                   kind: String = "command", type: String = "tool",
                   role: String? = nil, text: String? = nil,
                   status: String = "done",
                   turn: String? = nil,
                   parent: String = "card") throws -> V2TimelineItem {
    var content: [String: Any] = ["kind": kind, "parentItemId": parent]
    if let text { content["text"] = text }
    var object: [String: Any] = [
        "id": id, "sessionId": "s", "type": type, "status": status,
        "content": content,
        "source": turn.map { ["itemId": id, "turnId": $0] } ?? ["itemId": id],
        "orderSeq": order,
        "revision": 1, "updatedSeq": seq ?? order, "contentHash": "\(id)-\(seq ?? order)",
        "createdAt": "x", "updatedAt": "x",
    ]
    if let role { object["role"] = role }
    return try JSONDecoder().decode(V2TimelineItem.self,
                                    from: JSONSerialization.data(withJSONObject: object))
}

private func group(_ items: [V2TimelineItem]) -> [TimelineChatUnit] {
    TimelineChatGrouping.units(items: items, profile: .generic,
                               interactionTargets: [], excludesSubAgentChildren: false)
}

@Suite("SubAgent transcript memo")
struct SubAgentTranscriptMemoTests {

    /// pp 2026-12-04 prod card fc1db8999400: two child rows stamped with the
    /// main session's newer turn between rows of the dispatch turn. The panel
    /// keeps one run; the main timeline's default still splits on the turn.
    @Test func aForeignTurnStampDoesNotSplitThePanelRun() throws {
        let items = [
            try child("r1", 1, kind: "reasoning", type: "reasoning", turn: "A"),
            try child("t1", 2, turn: "A"),
            try child("r2", 3, kind: "reasoning", type: "reasoning", turn: "B"),
            try child("t2", 4, turn: "B"),
            try child("t3", 5, turn: "A"),
        ]
        let panel = TimelineChatGrouping.units(items: items, profile: .generic,
                                               interactionTargets: [],
                                               excludesSubAgentChildren: false,
                                               splitsOnTurnChange: false)
        #expect(panel.count == 1)
        guard case let .stepGroup(_, rowIDs) = panel.first else {
            Issue.record("expected one step group")
            return
        }
        #expect(rowIDs == ["r1", "t1", "r2", "t2", "t3"])

        let split = group(items)
        #expect(split.count == 3)
    }

    /// A SendMessage resume hangs its rows off the SendMessage call; the
    /// panel merges both lineages, and the two runs stay two groups.
    @Test func aResumedRunStartsItsOwnGroup() throws {
        let items = [
            try child("r1", 1, kind: "reasoning", type: "reasoning", turn: "A"),
            try child("t1", 2, turn: "A"),
            try child("r2", 3, kind: "reasoning", type: "reasoning", turn: "B", parent: "resume"),
            try child("t2", 4, turn: "B", parent: "resume"),
        ]
        let panel = TimelineChatGrouping.units(items: items, profile: .generic,
                                               interactionTargets: [],
                                               excludesSubAgentChildren: false,
                                               splitsOnTurnChange: false)
        #expect(panel.count == 2)
        let report = SubAgentGroupingSplit.report(units: panel, items: items)
        #expect(report.reasons == ["parent:card>resume"])
    }

    @Test func aWholesaleReplacementCountsHeldRowsThatMoved() throws {
        let old = [try child("a", 1), try child("b", 2), try child("c", 3)]
        let new = [try child("a", 1), try child("b", 5), try child("d", 6)]
        #expect(TimelineMoveCounter.movedCount(from: old, to: new) == 1)
        #expect(TimelineMoveCounter.movedCount(from: [], to: new) == 0)
    }

    @Test func unchangedRowsReuseTheUnits() throws {
        let memo = SubAgentTranscriptMemo()
        let items = [try child("a", 1), try child("b", 2)]
        var builds = 0
        let first = memo.units(cardID: "card", items: items, profile: .generic) {
            builds += 1; return group(items)
        }
        let second = memo.units(cardID: "card", items: items, profile: .generic) {
            builds += 1; return group(items)
        }
        #expect(first.rebuilt)
        #expect(!second.rebuilt)
        #expect(builds == 1)
        #expect(second.units == group(items))
    }

    @Test func aNewRowOrANewVersionRegroups() throws {
        let memo = SubAgentTranscriptMemo()
        let base = [try child("a", 1), try child("b", 2)]
        _ = memo.units(cardID: "card", items: base, profile: .generic) { group(base) }

        let appended = base + [try child("c", 3)]
        let afterAppend = memo.units(cardID: "card", items: appended, profile: .generic) { group(appended) }
        #expect(afterAppend.rebuilt)
        #expect(afterAppend.units == group(appended))

        let bumped = [appended[0], try child("b", 2, seq: 9), appended[2]]
        let afterBump = memo.units(cardID: "card", items: bumped, profile: .generic) { group(bumped) }
        #expect(afterBump.rebuilt)
        #expect(afterBump.units == group(bumped))
    }

    // A status flip alone (running → done) regroups even with the same
    // updatedSeq/contentHash, and so does a different runtime profile.
    @Test func statusOrProfileAloneRegroups() throws {
        let memo = SubAgentTranscriptMemo()
        let running = [try child("a", 1, status: "running")]
        _ = memo.units(cardID: "card", items: running, profile: .generic) { group(running) }
        let done = [try child("a", 1, status: "done")]
        let afterStatus = memo.units(cardID: "card", items: done, profile: .generic) { group(done) }
        #expect(afterStatus.rebuilt)
        let afterProfile = memo.units(cardID: "card", items: done, profile: .claudeCode) {
            TimelineChatGrouping.units(items: done, profile: .claudeCode,
                                       interactionTargets: [], excludesSubAgentChildren: false)
        }
        #expect(afterProfile.rebuilt)
    }

    @Test func anotherCardNeverReadsThisCardsUnits() throws {
        let memo = SubAgentTranscriptMemo()
        let items = [try child("a", 1)]
        _ = memo.units(cardID: "card-1", items: items, profile: .generic) { group(items) }
        let other = memo.units(cardID: "card-2", items: items, profile: .generic) { group(items) }
        #expect(other.rebuilt)
    }

    // Same answer as SubAgentProgress.finalOutputSummary's text rule, cached
    // or not, and it follows a row that starts carrying the summary.
    @Test func finalOutputFollowsTheRowsAndTheSummary() throws {
        let memo = SubAgentTranscriptMemo()
        let steps = [try child("a", 1)]
        #expect(memo.finalOutputSummary(summary: "  done  ", cardID: "card", items: steps) == "done")
        #expect(memo.finalOutputSummary(summary: "done", cardID: "card", items: steps) == "done")
        #expect(memo.finalOutputSummary(summary: nil, cardID: "card", items: steps) == nil)
        #expect(memo.finalOutputSummary(summary: " ", cardID: "card", items: steps) == nil)

        let reply = try child("m", 2, kind: "markdown", type: "message", role: "assistant", text: "done\n")
        let withReply = steps + [reply]
        // The reply already renders the summary, so the section stays hidden.
        #expect(memo.finalOutputSummary(summary: "done", cardID: "card", items: withReply) == nil)
        // And back once the summary differs from every row.
        #expect(memo.finalOutputSummary(summary: "other", cardID: "card", items: withReply) == "other")
    }
}
