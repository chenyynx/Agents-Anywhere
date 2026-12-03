import Foundation
import Testing
@testable import ClientCore

/// `pageBy=turn` (server schema v2_52+): history reads ask for whole turns; a page
/// the server cut at turn starts is applied as is, and a server that ignores
/// the parameter keeps the client-side turn-complete extension.
@Suite @MainActor struct TurnPagingTests {
    private func makeRepository(_ http: TestHTTPTransport) -> V2SessionRepository {
        let runtime = V2RuntimeAPI(transport: http)
        return V2SessionRepository(
            scope: V2ClientScope(serverURL: URL(string: "https://example.test/api/v2")!, accountID: "account"),
            detail: V2SessionDetailService(sessionAPI: V2SessionAPI(transport: http), runtimeAPI: runtime,
                                           realtimeAPI: TestRealtimeAPI()),
            interactions: V2RuntimeInteractionService(runtimeAPI: runtime),
            policy: V2SessionCachePolicy(), localStore: nil,
            sleep: { _ in try await Task.sleep(for: .milliseconds(1)) })
    }

    private func stepObject(order: Int) throws -> [String: Any] {
        var row = try itemObject(id: "step-\(order)", order: order, seq: order)
        row["type"] = "tool"
        row.removeValue(forKey: "role")
        row["content"] = ["name": "Read", "kind": "tool", "text": "step \(order)"]
        return row
    }

    private func snapshotResponse(items: [[String: Any]]) throws -> Data {
        var response = try fixtureObject("snapshot")
        var timeline = response["timeline"] as! [String: Any]
        timeline["items"] = items; timeline["hasMore"] = true
        response["timeline"] = timeline
        response["excludesAgentChildren"] = true
        response["deferredActivity"] = true
        return try JSONSerialization.data(withJSONObject: response)
    }

    private func historyCalls(_ http: TestHTTPTransport) -> [TestHTTPTransport.Call] {
        http.calls.filter { call in
            call.path.hasSuffix("/timeline") && call.query.contains { $0.name == "mode" && $0.value == "history" }
        }
    }

    @Test func thePageEchoDecodesAndDefaultsWhenAbsent() throws {
        let plain: V2SessionTimelinePage = try decode([
            "sessionId": "session", "items": [], "nextSeq": 10, "hasMore": false,
        ])
        #expect(plain.pageBy == nil)
        #expect(!plain.pagedByTurn)
        #expect(!plain.turnPartial)
        #expect(plain.firstTurnStartSeq == nil)

        let turn: V2SessionTimelinePage = try decode([
            "sessionId": "session", "items": [], "nextSeq": 10, "hasMore": true,
            "pageBy": "turn", "turnPartial": true, "firstTurnStartSeq": 41,
        ])
        #expect(turn.pagedByTurn)
        #expect(turn.turnPartial)
        #expect(turn.firstTurnStartSeq == 41)
    }

    /// A turn page whose oldest row is a step (a partial giant turn) is still
    /// one read: the server already decided the edge.
    @Test func aTurnPageIsAppliedWithoutExtraReads() async throws {
        let http = TestHTTPTransport()
        http.respond = { call in
            if call.path.hasSuffix("snapshot") {
                return try self.snapshotResponse(items: [try itemObject(id: "newest", order: 500, seq: 500)])
            }
            let rows = try (400..<500).map { try self.stepObject(order: $0) }
            let object: [String: Any] = [
                "sessionId": "session", "items": rows, "nextSeq": 1000, "hasMore": true,
                "excludesAgentChildren": true, "deferredActivity": true,
                "pageBy": "turn", "turnPartial": true,
            ]
            return try JSONSerialization.data(withJSONObject: object)
        }
        let repo = makeRepository(http)
        defer { repo.reset() }
        _ = try await repo.load(sessionId: "session")
        let data = try await repo.loadOlder(sessionId: "session")

        let calls = historyCalls(http)
        #expect(calls.count == 1)
        let query = calls.first?.query ?? []
        #expect(query.contains { $0.name == "pageBy" && $0.value == "turn" })
        #expect(query.contains { $0.name == "turns" && $0.value == String(V2TurnBoundary.turnsPerPage) })
        #expect(query.contains { $0.name == "limit" })
        #expect(data.items.first?.orderSeq == 400)
    }

    /// A server without the parameter answers a plain page; an edge inside a
    /// step run still reads on, as before.
    @Test func anOlderServerKeepsTheClientExtension() async throws {
        let http = TestHTTPTransport()
        http.respond = { call in
            if call.path.hasSuffix("snapshot") {
                return try self.snapshotResponse(items: [try itemObject(id: "newest", order: 500, seq: 500)])
            }
            let before = Int(call.query.first { $0.name == "beforeOrderSeq" }?.value ?? "0") ?? 0
            let rows: [[String: Any]]
            if before == 500 {
                rows = try (450..<500).map { try self.stepObject(order: $0) }
            } else {
                rows = try [itemObject(id: "user", order: 449, seq: 449)]
            }
            let object: [String: Any] = [
                "sessionId": "session", "items": rows, "nextSeq": 1000, "hasMore": before == 500,
                "excludesAgentChildren": true, "deferredActivity": true,
            ]
            return try JSONSerialization.data(withJSONObject: object)
        }
        let repo = makeRepository(http)
        defer { repo.reset() }
        _ = try await repo.load(sessionId: "session")
        let data = try await repo.loadOlder(sessionId: "session")

        #expect(historyCalls(http).count == 2)
        #expect(data.items.first?.orderSeq == 449)
    }
}
