import Foundation
import Testing
@testable import ClientCore

/// The cache limit evicts whole sessions through the repository, which
/// protects what it knows is in use: open (observed), dirty or carrying
/// local work, loading, streaming, plus the ids the caller names.
@Suite @MainActor struct CacheEvictionTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-cache-evict-\(UUID().uuidString)", isDirectory: true)
    }

    private static let ids = ["open", "idle", "drafted", "selected"]

    private static func snapshotData(for path: String) throws -> Data {
        let id = ids.first { path.contains("/\($0)/") } ?? "idle"
        var object = try fixtureObject("snapshot")
        var meta = object["session"] as! [String: Any]; meta["id"] = id; object["session"] = meta
        var state = object["state"] as! [String: Any]; state["sessionId"] = id; object["state"] = state
        var timeline = object["timeline"] as! [String: Any]
        timeline["items"] = try (1...3).map {
            try itemObject(id: "\(id)-\($0)", sessionID: id, order: $0, seq: $0)
        }
        timeline["hasMore"] = false
        object["timeline"] = timeline
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func enforcingTheLimitKeepsSessionsInUse() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        http.respond = { call in
            try call.path.hasSuffix("/snapshot")
                ? Self.snapshotData(for: call.path) : http.defaultResponse(call)
        }
        let repo = repository(transport: http, localStore: store)
        for id in Self.ids { _ = try await repo.load(sessionId: id) }
        await repo.flushCache()
        let database = try TimelineDatabase(path: url.appendingPathComponent("timeline.sqlite").path)
        defer { try? database.close() }
        for id in Self.ids { #expect(try database.rowCount(sessionID: id) == 3) }

        let observation = repo.observe(sessionId: "open")
        repo.session(id: "drafted").draft = "unsaved draft"

        _ = await repo.enforceCacheLimit(protecting: ["selected"], limitBytes: 0)
        #expect(try database.rowCount(sessionID: "idle") == 0)
        #expect(try database.rowCount(sessionID: "open") == 3)
        #expect(try database.rowCount(sessionID: "drafted") == 3)
        #expect(try database.rowCount(sessionID: "selected") == 3)
        _ = observation

        repo.reset(); await store.close(removing: true)
    }
}
