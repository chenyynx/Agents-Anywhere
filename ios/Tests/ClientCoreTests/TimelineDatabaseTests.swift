import Foundation
import GRDB
import Testing
@testable import ClientCore

@Suite @MainActor struct TimelineDatabaseTests {
    private func temporaryPath() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-timeline-db-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("timeline.sqlite")
    }

    private func snapshot(count: Int, sessionID: String = "session") throws -> TimelineSnapshot {
        try snapshot(indices: Array(1...count), sessionID: sessionID)
    }

    private func snapshot(indices: [Int], sessionID: String = "session") throws -> TimelineSnapshot {
        let rows = try indices.map { index in
            TimelineRow(
                id: "item-\(index)",
                orderSeq: index,
                updatedSeq: index,
                payload: try JSONSerialization.data(
                    withJSONObject: itemObject(id: "item-\(index)", order: index, seq: index)))
        }
        return TimelineSnapshot(
            sessionID: sessionID,
            cursor: "seq:10",
            hasOlderItems: true,
            hasNewerItems: false,
            excludesAgentChildren: false,
            pinned: false,
            lastAccess: 1_000,
            cacheBytes: Int64(rows.reduce(0) { $0 + $1.payload.count }),
            stateBlob: Data("state".utf8),
            rows: rows)
    }

    @Test func replaceAndReadTheNewestWindow() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 10))

        let fetched = try database.read(sessionID: "session", limit: 3)
        let read = try #require(fetched)
        #expect(read.rows.map(\.orderSeq) == [8, 9, 10])
        #expect(read.meta.cursor == "seq:10")
        #expect(read.meta.hasOlderItems)
        #expect(!read.meta.hasNewerItems)
        #expect(read.meta.stateBlob == Data("state".utf8))
        #expect(try database.rowCount(sessionID: "session") == 10)
    }

    @Test func replaceIsAuthoritativeAndIdempotent() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 10))
        try database.replace(try snapshot(count: 5))
        #expect(try database.rowCount(sessionID: "session") == 5)
        #expect(try database.rowIDs(sessionID: "session") == (1...5).map { "item-\($0)" })

        // Reopening the same file must not re-run the schema or clear rows.
        let reopened = try TimelineDatabase(path: path.path)
        defer { try? reopened.close() }
        #expect(try reopened.rowCount(sessionID: "session") == 5)
    }

    private func cacheSnapshot(sessionID: String, pinned: Bool,
                               lastAccess: Double, cacheBytes: Int64,
                               lastOpened: Double? = nil,
                               state: String = "state") -> TimelineSnapshot {
        TimelineSnapshot(
            sessionID: sessionID, cursor: "seq:1", hasOlderItems: false,
            hasNewerItems: false, excludesAgentChildren: false, pinned: pinned,
            lastAccess: lastAccess, cacheBytes: cacheBytes,
            stateBlob: Data(state.utf8),
            rows: [TimelineRow(id: "item-\(sessionID)", orderSeq: 1, updatedSeq: 1,
                               payload: Data(repeating: 0x78, count: 100))],
            lastOpened: lastOpened)
    }

    /// Whole sessions go oldest-opened first (a session never marked opened
    /// falls back to its last access), and only until the budget fits.
    /// Pinned and caller-protected sessions and every kind of saved user
    /// work — a draft, draft attachments, a pending or a queued send — stay.
    @Test func evictionFollowsLastOpenedAndKeepsEveryExemption() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        let sessions: [(id: String, lastAccess: Double, lastOpened: Double?, pinned: Bool, state: String)] = [
            ("recentlySaved", 100, 1, false, "{}"),
            ("neverOpened", 2, nil, false, "{}"),
            ("openedLater", 1, 5, false, "{}"),
            ("emptyWork", 100, 0.3, false, #"{"draft":"","pending":[],"queued":null}"#),
            ("pinned", 100, 0.1, true, "{}"),
            ("protected", 100, 0.1, false, "{}"),
            ("draft", 100, 0.1, false, #"{"draft":"keep me"}"#),
            ("attachments", 100, 0.1, false, #"{"draft":"","draftAttachments":[{"id":"a"}]}"#),
            ("pending", 100, 0.1, false, #"{"pending":[{"id":"p"}]}"#),
            ("queued", 100, 0.1, false, #"{"queued":[{"id":"q"}]}"#),
        ]
        for session in sessions {
            try database.replace(cacheSnapshot(sessionID: session.id, pinned: session.pinned,
                                               lastAccess: session.lastAccess, cacheBytes: 100,
                                               lastOpened: session.lastOpened, state: session.state))
        }
        #expect(try database.cacheUsage().bytes == 1_000)

        let first = try database.evict(toFit: 850, protecting: ["protected"])
        #expect(first == ["emptyWork", "recentlySaved"])
        #expect(try database.cacheUsage().bytes == 800)

        let second = try database.evict(toFit: 0, protecting: ["protected"])
        #expect(second == ["neverOpened", "openedLater"])
        for kept in ["pinned", "protected", "draft", "attachments", "pending", "queued"] {
            #expect(try database.rowCount(sessionID: kept) == 1, "\(kept) must keep its rows")
        }
        // An evicted session keeps its metadata row.
        #expect(try database.read(sessionID: "recentlySaved", limit: 10) != nil)
    }

    @Test func userWorkProbeReadsARealArchive() throws {
        let probe = repository(transport: TestHTTPTransport())
        let data = V2SessionData(snapshot: try ClientCoreTests.snapshot(items: [try itemObject()]))
        let session = probe.session(id: "session")
        let idle = try JSONEncoder().encode(V2SessionArchive(data: data, model: session).withoutItems())
        #expect(!TimelineDatabase.holdsUserWork(idle))
        session.draft = "draft"
        let drafted = try JSONEncoder().encode(V2SessionArchive(data: data, model: session).withoutItems())
        #expect(TimelineDatabase.holdsUserWork(drafted))
        session.draft = ""
        session.stage(.init(id: "client", content: "pending", attachmentIDs: []))
        let pending = try JSONEncoder().encode(V2SessionArchive(data: data, model: session).withoutItems())
        #expect(TimelineDatabase.holdsUserWork(pending))
        #expect(!TimelineDatabase.holdsUserWork(Data("not json".utf8)))
        probe.reset()
    }

    @Test func lastOpenedOnlyMovesForward() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.upsert(cacheSnapshot(sessionID: "s", pinned: false, lastAccess: 1,
                                          cacheBytes: 100, lastOpened: 5))
        #expect(try database.lastOpened(sessionID: "s") == 5)
        try database.markOpened(sessionID: "s", at: 3)
        #expect(try database.lastOpened(sessionID: "s") == 5)
        try database.markOpened(sessionID: "s", at: 7)
        #expect(try database.lastOpened(sessionID: "s") == 7)
        // A save without an open time, or with an older one, keeps it.
        try database.upsert(cacheSnapshot(sessionID: "s", pinned: false, lastAccess: 50,
                                          cacheBytes: 100))
        try database.upsert(cacheSnapshot(sessionID: "s", pinned: false, lastAccess: 51,
                                          cacheBytes: 100, lastOpened: 6))
        #expect(try database.lastOpened(sessionID: "s") == 7)
        try database.upsert(cacheSnapshot(sessionID: "s", pinned: false, lastAccess: 52,
                                          cacheBytes: 100, lastOpened: 9))
        #expect(try database.lastOpened(sessionID: "s") == 9)
        // A new row without an open time starts at its last access.
        try database.upsert(cacheSnapshot(sessionID: "t", pinned: false, lastAccess: 4,
                                          cacheBytes: 100))
        #expect(try database.lastOpened(sessionID: "t") == 4)
    }

    /// A database created before v3 gets `last_opened` backfilled from
    /// `last_access` on its first open.
    @Test func v3MigrationBackfillsLastOpenedFromLastAccess() throws {
        let path = temporaryPath()
        do {
            let database = try TimelineDatabase(path: path.path)
            try database.replace(cacheSnapshot(sessionID: "old", pinned: false,
                                               lastAccess: 42, cacheBytes: 100))
            // Roll the file back to its v2 shape.
            try database.pool.write { db in
                try db.execute(sql: "ALTER TABLE session_meta DROP COLUMN last_opened")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v3_last_opened'")
            }
            try database.close()
        }
        let migrated = try TimelineDatabase(path: path.path)
        defer { try? migrated.close() }
        #expect(try migrated.lastOpened(sessionID: "old") == 42)
        #expect(try migrated.rowCount(sessionID: "old") == 1)
    }

    @Test func trimEvictsLeastRecentlyUsedUnpinnedSessions() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(cacheSnapshot(sessionID: "old", pinned: false,
                                           lastAccess: 1, cacheBytes: 100))
        try database.replace(cacheSnapshot(sessionID: "pinned", pinned: true,
                                           lastAccess: 0, cacheBytes: 100))
        try database.replace(cacheSnapshot(sessionID: "new", pinned: false,
                                           lastAccess: 3, cacheBytes: 100))
        #expect(try database.cacheUsage() == LocalCacheUsage(bytes: 300, sessions: 3))

        let evicted = try database.trim(to: 150)
        #expect(evicted == ["old", "new"])
        #expect(try database.cacheUsage().bytes == 100)
        #expect(try database.rowCount(sessionID: "pinned") == 1)
        #expect(try database.rowCount(sessionID: "old") == 0)
        #expect(try database.rowCount(sessionID: "new") == 0)
    }

    /// No per-session row cap: a long session under the byte budget keeps
    /// every row (the old 5000-row cut left half sessions on disk).
    @Test func trimNeverCutsALongSessionInHalf() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 5_200))
        let evicted = try database.trim(to: .max)
        #expect(evicted.isEmpty)
        #expect(try database.rowCount(sessionID: "session") == 5_200)
        #expect(try database.hasOlderRows(sessionID: "session", beforeOrderSeq: 2))
    }

    @Test func clearCacheKeepsPinnedRowsAndSessionMeta() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(cacheSnapshot(sessionID: "free", pinned: false,
                                           lastAccess: 2, cacheBytes: 100))
        try database.replace(cacheSnapshot(sessionID: "pinned", pinned: true,
                                           lastAccess: 1, cacheBytes: 100))

        let cleared = try database.clearCache(keepingPinned: true)
        #expect(cleared == ["free"])
        #expect(try database.rowCount(sessionID: "free") == 0)
        #expect(try database.rowCount(sessionID: "pinned") == 1)
        #expect(try database.read(sessionID: "free", limit: 10) != nil)
    }

    private func rowSnapshot(updatedSeq: Int, payload: String) -> TimelineSnapshot {
        TimelineSnapshot(
            sessionID: "session", cursor: "seq:1", hasOlderItems: false,
            hasNewerItems: false, excludesAgentChildren: false, pinned: false,
            lastAccess: 1, cacheBytes: 0, stateBlob: Data("state".utf8),
            rows: [TimelineRow(id: "item", orderSeq: 1, updatedSeq: updatedSeq,
                               payload: Data(payload.utf8))])
    }

    @Test func upsertDoesNotOverwriteANewerRow() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(rowSnapshot(updatedSeq: 5, payload: "new"))
        try database.upsert(rowSnapshot(updatedSeq: 3, payload: "old"))
        let fetched = try database.read(sessionID: "session", limit: 10)
        let row = try #require(fetched?.rows.first)
        #expect(row.updatedSeq == 5)
        #expect(row.payload == Data("new".utf8))
    }

    @Test func upsertKeepsRowsOutsideTheCurrentWindow() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 300))
        try database.upsert(try snapshot(indices: Array(201...300)))
        #expect(try database.rowCount(sessionID: "session") == 300)
        #expect(try database.hasOlderRows(sessionID: "session", beforeOrderSeq: 201))
        #expect(try database.rowIDs(sessionID: "session").first == "item-1")
    }

    @Test func hasOlderRowsUsesTheOrderSeqBoundary() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 10))
        let hasOlder = try database.hasOlderRows(sessionID: "session", beforeOrderSeq: 6)
        let noOlderAtStart = try database.hasOlderRows(sessionID: "session", beforeOrderSeq: 1)
        let noOlderForMissing = try database.hasOlderRows(sessionID: "missing", beforeOrderSeq: 6)
        #expect(hasOlder)
        #expect(!noOlderAtStart)
        #expect(!noOlderForMissing)
    }

    @Test func removeSessionDeletesItsRowsAndMeta() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        try database.replace(try snapshot(count: 3))
        try database.removeSession("session")
        #expect(try database.rowCount(sessionID: "session") == 0)
        #expect(try database.read(sessionID: "session", limit: 10) == nil)
    }

    @Test func readMissingSessionReturnsNil() throws {
        let path = temporaryPath()
        let database = try TimelineDatabase(path: path.path)
        defer { try? database.close() }
        #expect(try database.read(sessionID: "missing", limit: 10) == nil)
    }
}
