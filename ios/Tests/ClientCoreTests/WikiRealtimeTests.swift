import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiRealtimeTests {
    private func event(
        _ kind: String,
        _ paths: [String] = []
    ) -> V2WikiChangeEvent {
        V2WikiChangeEvent(
            type: "wiki.changed",
            kind: kind,
            paths: paths,
            count: paths.count,
            at: nil
        )
    }

    @Test func wikiTicketScopeCarriesConnectorAndRoot() throws {
        let scope = V2WebSocketTicketScope(
            scope: .wiki(connectorId: "c1", root: "/srv/my vault")
        )
        let data = try JSONEncoder().encode(scope)
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        #expect(json["wiki"] as? Bool == true)
        #expect(json["connectorId"] as? String == "c1")
        #expect(json["root"] as? String == "/srv/my vault")
        #expect(json["dashboard"] as? Bool == false)
        #expect(json["phone"] as? Bool == false)
    }

    @Test func otherTicketScopesStayUnchanged() throws {
        let scope = V2WebSocketTicketScope(scope: .dashboard)
        let data = try JSONEncoder().encode(scope)
        let json = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        #expect(json["dashboard"] as? Bool == true)
        #expect(json["wiki"] as? Bool == false)
        #expect(json["connectorId"] == nil)
        #expect(json["root"] == nil)
    }

    @Test func changeEventDecodesServerPayload() throws {
        let json = """
        {"type":"wiki.changed","kind":"changes","paths":["笔记/A.md"],"count":1,"at":"2026-11-30T12:00:00Z"}
        """.data(using: .utf8)!
        let event = try JSONDecoder().decode(V2WikiChangeEvent.self, from: json)
        #expect(event.type == "wiki.changed")
        #expect(event.kind == "changes")
        #expect(event.paths == ["笔记/A.md"])
        #expect(event.count == 1)
    }

    @Test func aQuietKeepaliveIsNotAChange() throws {
        let json = #"{"type":"keepalive","serverTime":"2026-11-30T12:00:00Z"}"#
            .data(using: .utf8)!
        let event = try JSONDecoder().decode(V2WikiChangeEvent.self, from: json)
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event)
        #expect(accumulator.hasPending == false)
        #expect(accumulator.commit() == false)
        #expect(accumulator.revision == 0)
    }

    @Test func aDebounceWindowUnionsPathsAndBumpsRevisionOnce() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("changes", ["B.md", "A.md"]))
        accumulator.receive(event("changes", ["B.md", "C.md"]))
        #expect(accumulator.hasPending)
        #expect(accumulator.commit())
        #expect(accumulator.revision == 1)
        #expect(accumulator.paths == ["A.md", "B.md", "C.md"])
        #expect(accumulator.resync == false)
        #expect(accumulator.commit() == false)
        #expect(accumulator.revision == 1)
    }

    @Test func resyncSupersedesPathsInTheSameWindow() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("changes", ["A.md"]))
        accumulator.receive(event("resync", ["B.md"]))
        #expect(accumulator.commit())
        #expect(accumulator.revision == 1)
        #expect(accumulator.resync)
        #expect(accumulator.paths.isEmpty)
        #expect(accumulator.commit() == false)
    }

    @Test func pathsAfterAResyncDoNotResurrectAPartialWindow() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("resync"))
        accumulator.receive(event("changes", ["A.md"]))
        #expect(accumulator.commit())
        #expect(accumulator.resync)
        #expect(accumulator.paths.isEmpty)
    }

    @Test func discardingPendingDropsTheOpenWindow() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("changes", ["A.md"]))
        accumulator.discardPending()
        #expect(accumulator.hasPending == false)
        #expect(accumulator.commit() == false)
        #expect(accumulator.revision == 0)
    }

    @Test func pathlessChangeDoesNotWakeTheUi() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("changes"))
        #expect(accumulator.hasPending == false)
        #expect(accumulator.commit() == false)
    }

    @Test func affectsNoteOnlyForItsOwnPath() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("changes", ["附件/photo.jpg"]))
        #expect(accumulator.commit())
        #expect(accumulator.affectsNote("笔记/A.md") == false)
        #expect(accumulator.affectsNote("附件/photo.jpg"))

        accumulator.receive(event("changes", ["笔记/B.md"]))
        #expect(accumulator.commit())
        // Another note's body does not repaint this page; backlinks refresh on
        // the next visit instead of on every vault write.
        #expect(accumulator.affectsNote("笔记/A.md") == false)
        #expect(accumulator.affectsNote("笔记/B.md"))
    }

    @Test func resyncAffectsEveryNote() {
        var accumulator = WikiRealtimeAccumulator()
        accumulator.receive(event("resync"))
        #expect(accumulator.commit())
        #expect(accumulator.affectsNote("笔记/A.md"))
    }
}
