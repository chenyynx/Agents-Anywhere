import Foundation
import GRDB

/// The last mirror snapshot for one vault: everything the list and the tree
/// need, without touching the network.
nonisolated struct WikiMirrorSnapshot: Sendable {
    let notes: [WikiNoteSummary]
    let attachments: [WikiAttachmentSummary]
    let directories: [String]
    let attachmentsTruncated: Bool
    let lastScanAt: Date?
}

/// A note whose body still has to be (re)fetched into the mirror. `modified`
/// and `size` are the scan stamps the fetch must still match.
nonisolated struct WikiMirrorPendingNote: Sendable {
    let path: String
    let modified: Date
    let size: Int
}

/// Read-only GRDB mirror of one Wiki vault: the scan's metadata plus the note
/// bodies the phone has cached. The connector host stays the only source of
/// truth; this store only makes the wiki readable before (or without) the
/// network, and keeps the `sha256` that a later write uses as `ifMatch`.
///
/// One store per vault, owned by `WikiModel`; switching vaults closes it and
/// opens the next one. Database work runs on this actor, never on the main
/// actor (the tab-switch budget is 120 ms).
actor WikiMirrorStore {
    /// The connector clips reads at this size; bigger notes stay pending and
    /// are never cached.
    nonisolated static let maxContentBytes = 1_048_576

    /// `Caches`-style location under Application Support, next to the other
    /// offline stores. Rebuildable, so it is excluded from backups.
    nonisolated static let defaultDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("AgentsAnywhere/WikiMirror/v1", isDirectory: true)

    private let pool: DatabasePool

    init(directory: URL, vaultID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)

        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA busy_timeout = 1000")
            // DatabasePool prepares reader connections too; these pragmas are
            // writable-connection only and fail with SQLITE_READONLY otherwise.
            if !db.configuration.readonly {
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
                try db.execute(sql: "PRAGMA auto_vacuum = FULL")
            }
        }
        let path = directory.appendingPathComponent("wiki-\(vaultID).sqlite").path
        pool = try DatabasePool(path: path, configuration: configuration)
        try Self.migrator.migrate(pool)
    }

    private nonisolated static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_wiki_mirror") { db in
            try db.create(table: "note") { table in
                table.column("path", .text).primaryKey()
                table.column("title", .text).notNull()
                table.column("folder", .text).notNull()
                table.column("modified", .double).notNull()
                table.column("size", .integer).notNull()
                table.column("content", .text)
                table.column("content_sha256", .text)
                table.column("content_modified", .double)
                table.column("content_size", .integer)
                // 0 pending, 1 cached, 2 skipped (binary or too large to read).
                table.column("content_state", .integer).notNull().defaults(to: 0)
                table.column("scan_token", .integer).notNull().defaults(to: 0)
            }
            try db.create(index: "note_folder", on: "note", columns: ["folder"])
            try db.create(table: "attachment") { table in
                table.column("path", .text).primaryKey()
                table.column("name", .text).notNull()
                table.column("size", .integer).notNull()
                table.column("modified", .double).notNull()
                table.column("scan_token", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "directory") { table in
                table.column("path", .text).primaryKey()
                table.column("scan_token", .integer).notNull().defaults(to: 0)
            }
            try db.create(table: "mirror_meta") { table in
                table.column("key", .text).primaryKey()
                table.column("value", .text).notNull()
            }
        }
        return migrator
    }

    // MARK: - Reads

    func snapshot() throws -> WikiMirrorSnapshot {
        try pool.read { db in
            let notes = try Row.fetchAll(
                db,
                sql: "SELECT path, title, modified, size FROM note ORDER BY path"
            ).map { row in
                let path: String = row["path"]
                let title: String = row["title"]
                let modified: Double = row["modified"]
                let size: Int = row["size"]
                return WikiNoteSummary(
                    path: path,
                    title: title,
                    modified: Date(timeIntervalSince1970: modified),
                    size: size
                )
            }
            let attachments = try Row.fetchAll(
                db,
                sql: "SELECT path, name, size, modified FROM attachment ORDER BY path"
            ).map { row in
                let path: String = row["path"]
                let name: String = row["name"]
                let size: Int = row["size"]
                let modified: Double = row["modified"]
                return WikiAttachmentSummary(
                    path: path,
                    name: name,
                    size: size,
                    modified: Date(timeIntervalSince1970: modified)
                )
            }
            let directories = try String.fetchAll(
                db,
                sql: "SELECT path FROM directory ORDER BY path"
            )
            let lastScan = try String.fetchOne(
                db,
                sql: "SELECT value FROM mirror_meta WHERE key = 'last_scan_at'"
            ).flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            let truncated = try String.fetchOne(
                db,
                sql: "SELECT value FROM mirror_meta WHERE key = 'attachments_truncated'"
            ) == "1"
            return WikiMirrorSnapshot(
                notes: notes,
                attachments: attachments,
                directories: directories,
                attachmentsTruncated: truncated,
                lastScanAt: lastScan
            )
        }
    }

    /// Note bodies whose mirror copy is missing or older than the last scan,
    /// newest first with root notes ahead of nested ones.
    func pendingNotes(limit: Int) throws -> [WikiMirrorPendingNote] {
        try pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT path, modified, size FROM note
                    WHERE content_state = 0 AND size <= ?
                    ORDER BY (folder = '') DESC, modified DESC, path
                    LIMIT ?
                    """,
                arguments: [Self.maxContentBytes, limit]
            ).map { row in
                let path: String = row["path"]
                let modified: Double = row["modified"]
                let size: Int = row["size"]
                return WikiMirrorPendingNote(
                    path: path,
                    modified: Date(timeIntervalSince1970: modified),
                    size: size
                )
            }
        }
    }

    /// The cached body for one note, or nil when it was never fetched.
    func note(path: String) throws -> WikiNote? {
        try pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT title, content, content_sha256, modified FROM note WHERE path = ? AND content IS NOT NULL",
                arguments: [path]
            ) else { return nil }
            let title: String = row["title"]
            let content: String = row["content"]
            let sha: String? = row["content_sha256"]
            let modified: Double = row["modified"]
            return WikiNote(
                path: path,
                title: title,
                content: content,
                sha256: sha ?? "",
                modified: Date(timeIntervalSince1970: modified),
                isCached: true
            )
        }
    }

    // MARK: - Writes

    /// Reconciles one scan into the mirror in a single transaction. Content is
    /// kept when a note's stamp did not move; a moved stamp re-queues the body
    /// but keeps the old text so offline reading still works.
    func applyScan(_ scan: WikiScanResult, scannedAt: Date) throws {
        try pool.write { db in
            let token = try Self.nextScanToken(db)

            for note in scan.notes {
                let modified = note.modified.timeIntervalSince1970
                if let row = try Row.fetchOne(
                    db,
                    sql: "SELECT modified, size, content_state FROM note WHERE path = ?",
                    arguments: [note.path]
                ) {
                    let existingModified: Double = row["modified"]
                    let existingSize: Int = row["size"]
                    let existingState: Int = row["content_state"]
                    let sameStamp = existingModified == modified && existingSize == note.size
                    try db.execute(
                        sql: """
                            UPDATE note
                            SET title = ?, folder = ?, modified = ?, size = ?,
                                content_state = ?, scan_token = ?
                            WHERE path = ?
                            """,
                        arguments: [
                            note.title, note.folder, modified, note.size,
                            sameStamp ? existingState : 0, token, note.path,
                        ]
                    )
                } else {
                    try db.execute(
                        sql: """
                            INSERT INTO note
                                (path, title, folder, modified, size, content_state, scan_token)
                            VALUES (?, ?, ?, ?, ?, 0, ?)
                            """,
                        arguments: [note.path, note.title, note.folder, modified, note.size, token]
                    )
                }
            }
            // A capped note walk is partial, not authoritative: keep rows the
            // walk did not reach (and their cached bodies).
            if !scan.notesTruncated {
                try db.execute(sql: "DELETE FROM note WHERE scan_token <> ?", arguments: [token])
            }

            // A failed attachment walk is partial, not authoritative: keep the
            // rows from the previous scan instead of deleting files that still
            // exist.
            if !scan.attachmentsTruncated {
                for attachment in scan.attachments {
                    try db.execute(
                        sql: """
                            INSERT INTO attachment (path, name, size, modified, scan_token)
                            VALUES (?, ?, ?, ?, ?)
                            ON CONFLICT(path) DO UPDATE SET
                                name = excluded.name,
                                size = excluded.size,
                                modified = excluded.modified,
                                scan_token = excluded.scan_token
                            """,
                        arguments: [
                            attachment.path, attachment.name, attachment.size,
                            attachment.modified.timeIntervalSince1970, token,
                        ]
                    )
                }
                try db.execute(sql: "DELETE FROM attachment WHERE scan_token <> ?", arguments: [token])
            }

            for directory in scan.directories {
                try db.execute(
                    sql: """
                        INSERT INTO directory (path, scan_token) VALUES (?, ?)
                        ON CONFLICT(path) DO UPDATE SET scan_token = excluded.scan_token
                        """,
                    arguments: [directory, token]
                )
            }
            if !scan.notesTruncated {
                try db.execute(sql: "DELETE FROM directory WHERE scan_token <> ?", arguments: [token])
            }

            try Self.setMeta(db, "last_scan_at", String(scannedAt.timeIntervalSince1970))
            try Self.setMeta(db, "attachments_truncated", scan.attachmentsTruncated ? "1" : "0")
            try Self.setMeta(db, "scan_token", String(token))
        }
    }

    /// Stores one freshly read body. The conditional stamp makes a scan that
    /// landed while the read was in flight win: the body is simply queued
    /// again instead of being stamped against newer metadata.
    func storeContent(
        path: String,
        content: String,
        sha256: String,
        expectedModified: Date,
        expectedSize: Int
    ) throws {
        try pool.write { db in
            try db.execute(
                sql: """
                    UPDATE note
                    SET content = ?, content_sha256 = ?,
                        content_modified = modified, content_size = size,
                        content_state = 1
                    WHERE path = ? AND modified = ? AND size = ?
                    """,
                arguments: [
                    content, sha256, path,
                    expectedModified.timeIntervalSince1970, expectedSize,
                ]
            )
        }
    }

    /// A note the connector cannot hand back as text (binary or clipped).
    /// Keeping it out of the pending queue avoids retrying it every scan.
    func markSkipped(path: String, expectedModified: Date, expectedSize: Int) throws {
        try pool.write { db in
            try db.execute(
                sql: """
                    UPDATE note SET content_state = 2
                    WHERE path = ? AND modified = ? AND size = ?
                    """,
                arguments: [path, expectedModified.timeIntervalSince1970, expectedSize]
            )
        }
    }

    func close() throws {
        try pool.close()
    }

    // MARK: - Removal

    /// Deletes one vault's mirror files. The pool must be closed first.
    nonisolated static func removeFiles(directory: URL, vaultID: String) {
        let file = directory.appendingPathComponent("wiki-\(vaultID).sqlite")
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: file.path + suffix)
        }
    }

    // MARK: - Helpers

    private nonisolated static func nextScanToken(_ db: Database) throws -> Int {
        let stored = try String.fetchOne(
            db,
            sql: "SELECT value FROM mirror_meta WHERE key = 'scan_token'"
        ) ?? "0"
        return (Int(stored) ?? 0) + 1
    }

    private nonisolated static func setMeta(_ db: Database, _ key: String, _ value: String) throws {
        try db.execute(
            sql: """
                INSERT INTO mirror_meta (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
            arguments: [key, value]
        )
    }
}
