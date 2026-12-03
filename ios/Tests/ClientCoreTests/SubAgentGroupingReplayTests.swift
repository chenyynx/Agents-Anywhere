import Foundation
import Testing
@testable import ClientCore

// Replay of production SubAgent child rows (diag 2026-12-04: the SubAgent
// detail page showed its steps 「碎成小组」, also with a single SubAgent).
// The fixtures are the stored rows of two prod cards (long strings trimmed to
// 160 chars, timestamps normalised; grouping reads neither). They go through
// the panel's own path: `SubAgentProgress.activityRows` (visibility gate +
// orderSeq merge) then `TimelineChatGrouping.units` with children included.
// If the stored rows already split, the failure message names why.

private func fixtureRows(_ name: String) throws -> [V2TimelineItem] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json",
                                             subdirectory: "Fixtures"))
    let data = try Data(contentsOf: url)
    let json = try JSONDecoder().decode(JSONValue.self, from: data)
    guard case let .array(values) = json else { throw CocoaError(.coderReadCorrupt) }
    return try values.map { try V2TimelineItem(json: $0) }
}

private func card(_ id: String) throws -> SubAgentCard {
    let object: [String: Any] = [
        "id": id, "sessionId": "sess_013QjGJbd-Lfvw", "type": "tool", "status": "done",
        "role": "assistant", "content": ["kind": "agent_call", "toolName": "Agent"],
        "source": [String: Any](), "orderSeq": 1, "revision": 1, "updatedSeq": 1,
        "contentHash": id, "createdAt": "2026-10-28T00:00:00Z",
        "updatedAt": "2026-10-28T00:00:00Z",
    ]
    let data = try JSONSerialization.data(withJSONObject: object)
    let item = try JSONDecoder().decode(V2TimelineItem.self, from: data)
    return try #require(SubAgentProgress.card(item))
}

private func replay(_ fixture: String, cardID: String)
    throws -> (rows: Int, report: SubAgentGroupingSplit.Report, units: [TimelineChatUnit]) {
    let items = try fixtureRows(fixture)
    let rows = SubAgentProgress.activityRows(of: try card(cardID), in: items)
    let units = TimelineChatGrouping.units(items: rows, profile: .generic,
                                           interactionTargets: [],
                                           excludesSubAgentChildren: false)
    return (rows.count, SubAgentGroupingSplit.report(units: units, items: rows), units)
}

@Suite("SubAgent grouping replay (prod rows)")
struct SubAgentGroupingReplayTests {

    // 196 rows: reasoning/tool alternating, one closing markdown message.
    @Test func storedRowsOfOneCardFormOneStepGroup() throws {
        let result = try replay("subagent-children-d9db",
                                cardID: "claude_tool_d9dbccc869c2325025585b99")
        let detail = SubAgentGroupingSplit.detail(result.report, rows: result.rows)
        #expect(result.rows == 196, "visible rows \(result.rows)")
        #expect(result.report.stepGroups == 1, "split: \(detail)")
        #expect(result.report.messages == 1, "split: \(detail)")
        #expect(result.report.standalones == 0, "split: \(detail)")
    }

    // 287 rows with two mid-run markdown messages: the only legitimate splits
    // are those two messages (three step groups, both reasons msg:assistant).
    @Test func storedRowsSplitOnlyAtTheirOwnMessages() throws {
        let result = try replay("subagent-children-6aa6",
                                cardID: "claude_tool_6aa6ee675377b86dfe5ad1b2")
        let detail = SubAgentGroupingSplit.detail(result.report, rows: result.rows)
        #expect(result.report.standalones == 0, "split: \(detail)")
        #expect(result.report.reasons.allSatisfy { $0 == "msg:assistant" }, "split: \(detail)")
        #expect(result.report.stepGroups == result.report.messages
                    || result.report.stepGroups == result.report.messages + 1,
                "split: \(detail)")
    }

    // The reason probe itself: a turn change between steps is named.
    @Test func reportNamesATurnSplit() throws {
        func step(_ id: String, _ order: Int, turn: String) throws -> V2TimelineItem {
            let object: [String: Any] = [
                "id": id, "sessionId": "s", "type": "tool", "status": "done",
                "content": ["kind": "command", "parentItemId": "card"],
                "source": ["itemId": id, "turnId": turn], "orderSeq": order,
                "revision": 1, "updatedSeq": order, "contentHash": id,
                "createdAt": "x", "updatedAt": "x",
            ]
            return try JSONDecoder().decode(V2TimelineItem.self,
                                            from: JSONSerialization.data(withJSONObject: object))
        }
        let items = [try step("a", 1, turn: "turn-1"), try step("b", 2, turn: "turn-2")]
        let units = TimelineChatGrouping.units(items: items, profile: .generic,
                                               interactionTargets: [],
                                               excludesSubAgentChildren: false)
        let report = SubAgentGroupingSplit.report(units: units, items: items)
        #expect(report.stepGroups == 2)
        #expect(report.reasons == ["turn:turn-1>turn-2"])
    }
}
