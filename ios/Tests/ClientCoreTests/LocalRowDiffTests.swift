import Foundation
import GRDB
import Testing
@testable import ClientCore

/// Row-diff persistence: a save writes only the rows that changed since the
/// last confirmed write, deletes the rows proven gone, and keeps its dirty
/// marks until the store confirms the write.
@Suite @MainActor struct LocalRowDiffTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-row-diff-\(UUID().uuidString)", isDirectory: true)
    }

    private func snapshotData(_ items: [[String: Any]]) throws -> Data {
        var object = try fixtureObject("snapshot")
        var meta = object["session"] as! [String: Any]; meta["id"] = "session"; object["session"] = meta
        var state = object["state"] as! [String: Any]; state["sessionId"] = "session"; object["state"] = state
        var timeline = object["timeline"] as! [String: Any]
        timeline["items"] = items
        timeline["hasMore"] = false
        object["timeline"] = timeline
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func rows(_ range: ClosedRange<Int>) throws -> [[String: Any]] {
        try range.map { try itemObject(id: "item-\($0)", order: $0, seq: $0) }
    }

    private func payload(_ database: TimelineDatabase, _ id: String) throws -> Data? {
        try database.pool.read { db in
            try Data.fetchOne(db, sql: """
                SELECT payload FROM timeline_items WHERE session_id = 'session' AND item_id = ?
                """, arguments: [id])
        }
    }

    /// Overwrites one stored payload behind the store's back. A save that
    /// rewrote every row would replace it; a row-diff save leaves it alone.
    private func mark(_ database: TimelineDatabase, _ id: String) throws {
        try database.pool.write { db in
            try db.execute(sql: """
                UPDATE timeline_items SET payload = ? WHERE session_id = 'session' AND item_id = ?
                """, arguments: [Data("marker".utf8), id])
        }
    }

    private func draft(_ database: TimelineDatabase) throws -> String? {
        guard let blob = try database.savedStateBlob(sessionID: "session") else { return nil }
        return try JSONDecoder().decode(V2SessionArchive.self, from: blob).draft
    }

    private func jsonFiles(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
            .filter { $0.hasPrefix("session-") || $0.hasPrefix("state-") }
    }

    @Test func aSaveWritesOnlyChangedRowsAndDeletesTheMissingOnes() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        var served = try rows(1...5)
        http.respond = { call in
            try call.path.hasSuffix("/snapshot") ? snapshotData(served) : http.defaultResponse(call)
        }
        let repo = repository(transport: http, localStore: store)
        _ = try await repo.load(sessionId: "session")
        await repo.flushCache()
        let database = try TimelineDatabase(path: url.appendingPathComponent("timeline.sqlite").path)
        defer { try? database.close() }
        #expect(try database.rowIDs(sessionID: "session") == (1...5).map { "item-\($0)" })
        #expect(jsonFiles(url).isEmpty)

        // A draft-only change writes the state half and no row.
        try mark(database, "item-1")
        repo.session(id: "session").draft = "row diff draft"
        repo.draftDidChange(sessionID: "session")
        await repo.flushCache()
        #expect(try payload(database, "item-1") == Data("marker".utf8))
        #expect(try draft(database) == "row diff draft")

        // An authoritative snapshot edits item-2 and drops item-5: only the
        // edited row is written and the dropped one is deleted.
        served = try (1...4).map { index in
            try index == 2
                ? itemObject(id: "item-2", order: 2, revision: 2, seq: 6, text: "edited")
                : itemObject(id: "item-\(index)", order: index, seq: index)
        }
        _ = try await repo.refresh(sessionId: "session")
        await repo.flushCache()
        #expect(try database.rowIDs(sessionID: "session") == (1...4).map { "item-\($0)" })
        #expect(try payload(database, "item-1") == Data("marker".utf8))
        let edited = try #require(try payload(database, "item-2"))
        #expect(String(decoding: edited, as: UTF8.self).contains("edited"))

        repo.reset(); await store.close(removing: true)
    }

    /// A failed write keeps the entry dirty (and the archive safe in a JSON
    /// file meanwhile); the next flush writes it, then retires the JSON.
    @Test func aFailedWriteKeepsTheDirtyMarksAndRetries() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        let served = try rows(1...3)
        http.respond = { call in
            try call.path.hasSuffix("/snapshot") ? snapshotData(served) : http.defaultResponse(call)
        }
        let repo = repository(transport: http, localStore: store)
        _ = try await repo.load(sessionId: "session")
        await repo.flushCache()
        let database = try TimelineDatabase(path: url.appendingPathComponent("timeline.sqlite").path)
        defer { try? database.close() }

        try await database.pool.write { db in
            for (name, event) in [("fail_meta_insert", "INSERT"), ("fail_meta_update", "UPDATE")] {
                try db.execute(sql: """
                    CREATE TRIGGER \(name) BEFORE \(event) ON session_meta
                    BEGIN SELECT RAISE(ABORT, 'injected'); END
                    """)
            }
        }
        repo.session(id: "session").draft = "survives a failed write"
        repo.draftDidChange(sessionID: "session")
        await repo.flushCache()
        #expect(try draft(database) != "survives a failed write")
        // The safety net holds the whole archive until the retry lands.
        #expect(!jsonFiles(url).isEmpty)
        let fallback = await V2LocalStore(directory: url, timelineDatabaseEnabled: false)
            .restoreSession("session")
        #expect(fallback?.archive.draft == "survives a failed write")

        try await database.pool.write { db in
            try db.execute(sql: "DROP TRIGGER fail_meta_insert")
            try db.execute(sql: "DROP TRIGGER fail_meta_update")
        }
        // Nothing changed since the failure: only the kept dirty mark makes
        // this flush write.
        await repo.flushCache()
        #expect(try draft(database) == "survives a failed write")
        #expect(try database.rowIDs(sessionID: "session") == (1...3).map { "item-\($0)" })
        #expect(jsonFiles(url).isEmpty)

        repo.reset(); await store.close(removing: true)
    }

    /// After the store dropped a session's rows on its own (eviction, clear),
    /// the caller's marks are stale: the next save writes the whole window.
    @Test func aSaveAfterEvictionWritesTheWholeWindow() async throws {
        let url = location(); defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let http = TestHTTPTransport()
        let served = try rows(1...4)
        http.respond = { call in
            try call.path.hasSuffix("/snapshot") ? snapshotData(served) : http.defaultResponse(call)
        }
        let repo = repository(transport: http, localStore: store)
        _ = try await repo.load(sessionId: "session")
        await repo.flushCache()
        #expect(await store.trimCache(to: 0) == ["session"])

        repo.session(id: "session").draft = "after eviction"
        repo.draftDidChange(sessionID: "session")
        await repo.flushCache()
        let database = try TimelineDatabase(path: url.appendingPathComponent("timeline.sqlite").path)
        defer { try? database.close() }
        #expect(try database.rowIDs(sessionID: "session") == (1...4).map { "item-\($0)" })
        #expect(try draft(database) == "after eviction")

        repo.reset(); await store.close(removing: true)
    }
}
