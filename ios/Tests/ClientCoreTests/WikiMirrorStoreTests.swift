import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiMirrorStoreTests {
    private func tempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-wiki-mirror-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func note(_ path: String, modified: Double = 1, size: Int = 10) -> WikiNoteSummary {
        WikiNoteSummary(
            path: path,
            title: (path as NSString).lastPathComponent,
            modified: Date(timeIntervalSince1970: modified),
            size: size
        )
    }

    private func scan(
        notes: [WikiNoteSummary],
        attachments: [WikiAttachmentSummary] = [],
        directories: [String] = [],
        truncated: Bool = false,
        notesTruncated: Bool = false
    ) -> WikiScanResult {
        WikiScanResult(
            notes: notes,
            attachments: attachments,
            directories: directories,
            attachmentsTruncated: truncated,
            notesTruncated: notesTruncated
        )
    }

    @Test func scanRoundTripsThroughTheSnapshot() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        let attachment = WikiAttachmentSummary(
            path: "img/a.jpeg",
            name: "a.jpeg",
            size: 42,
            modified: Date(timeIntervalSince1970: 50)
        )
        try await store.applyScan(
            scan(
                notes: [note("A.md", modified: 100)],
                attachments: [attachment],
                directories: ["Folder"]
            ),
            scannedAt: Date(timeIntervalSince1970: 200)
        )

        let snapshot = try await store.snapshot()
        #expect(snapshot.notes.map(\.path) == ["A.md"])
        #expect(snapshot.attachments.map(\.path) == ["img/a.jpeg"])
        #expect(snapshot.directories == ["Folder"])
        #expect(snapshot.attachmentsTruncated == false)
        #expect(snapshot.lastScanAt == Date(timeIntervalSince1970: 200))
        try await store.close()
    }

    @Test func rescanDropsVanishedRows() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("A.md"), note("B.md")], directories: ["Folder"]),
            scannedAt: Date()
        )
        try await store.applyScan(scan(notes: [note("B.md")]), scannedAt: Date())

        let snapshot = try await store.snapshot()
        #expect(snapshot.notes.map(\.path) == ["B.md"])
        #expect(snapshot.directories.isEmpty)
        try await store.close()
    }

    @Test func contentSurvivesUnchangedStampsAndRequeuesOnChange() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("A.md", modified: 10, size: 5)]),
            scannedAt: Date()
        )
        let firstPending = try await store.pendingNotes(limit: 10)
        #expect(firstPending.map(\.path) == ["A.md"])

        try await store.storeContent(
            path: "A.md",
            content: "# A",
            sha256: "sha1",
            expectedModified: Date(timeIntervalSince1970: 10),
            expectedSize: 5
        )
        let afterStore = try await store.pendingNotes(limit: 10)
        #expect(afterStore.isEmpty)

        // Same stamp: the body stays fresh.
        try await store.applyScan(
            scan(notes: [note("A.md", modified: 10, size: 5)]),
            scannedAt: Date()
        )
        let sameStamp = try await store.pendingNotes(limit: 10)
        #expect(sameStamp.isEmpty)

        // Moved stamp: the body is queued again but the old text stays
        // readable for offline use.
        try await store.applyScan(
            scan(notes: [note("A.md", modified: 11, size: 6)]),
            scannedAt: Date()
        )
        let changedStamp = try await store.pendingNotes(limit: 10)
        #expect(changedStamp.map(\.path) == ["A.md"])
        let cached = try await store.note(path: "A.md")
        #expect(cached?.content == "# A")
        #expect(cached?.isCached == true)
        try await store.close()
    }

    @Test func staleContentStampsAreIgnored() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("A.md", modified: 10, size: 5)]),
            scannedAt: Date()
        )
        // A scan landed while the read was in flight: the body must not be
        // stamped against the newer metadata.
        try await store.storeContent(
            path: "A.md",
            content: "# Old",
            sha256: "sha-old",
            expectedModified: Date(timeIntervalSince1970: 20),
            expectedSize: 5
        )
        let cached = try await store.note(path: "A.md")
        #expect(cached == nil)
        let pending = try await store.pendingNotes(limit: 10)
        #expect(pending.map(\.path) == ["A.md"])
        try await store.close()
    }

    @Test func skippedNotesLeaveTheQueueUntilTheyChange() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("Bin.md", modified: 10, size: 5)]),
            scannedAt: Date()
        )
        try await store.markSkipped(
            path: "Bin.md",
            expectedModified: Date(timeIntervalSince1970: 10),
            expectedSize: 5
        )
        let skipped = try await store.pendingNotes(limit: 10)
        #expect(skipped.isEmpty)

        // The file changed, so the mirror may read it again.
        try await store.applyScan(
            scan(notes: [note("Bin.md", modified: 11, size: 6)]),
            scannedAt: Date()
        )
        let pending = try await store.pendingNotes(limit: 10)
        #expect(pending.map(\.path) == ["Bin.md"])
        try await store.close()
    }

    @Test func oversizedNotesAreNeverQueued() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        let big = note("Big.md", modified: 1, size: WikiMirrorStore.maxContentBytes + 1)
        try await store.applyScan(scan(notes: [big]), scannedAt: Date())

        let pending = try await store.pendingNotes(limit: 10)
        #expect(pending.isEmpty)
        try await store.close()
    }

    @Test func truncatedAttachmentScanKeepsPreviousRows() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        let attachment = WikiAttachmentSummary(
            path: "img/a.jpeg",
            name: "a.jpeg",
            size: 42,
            modified: Date(timeIntervalSince1970: 50)
        )
        try await store.applyScan(
            scan(notes: [], attachments: [attachment]),
            scannedAt: Date()
        )
        // The attachment walk failed this time: its empty result must not
        // delete files the previous scan saw.
        try await store.applyScan(
            scan(notes: [], attachments: [], truncated: true),
            scannedAt: Date()
        )

        let snapshot = try await store.snapshot()
        #expect(snapshot.attachments.map(\.path) == ["img/a.jpeg"])
        #expect(snapshot.attachmentsTruncated == true)
        try await store.close()
    }

    @Test func staleSkipStampsAreIgnored() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("A.md", modified: 10, size: 5)]),
            scannedAt: Date()
        )
        // A scan landed between the read and the skip: the fresh row must
        // stay pending instead of being skipped against the wrong stamp.
        try await store.markSkipped(
            path: "A.md",
            expectedModified: Date(timeIntervalSince1970: 20),
            expectedSize: 5
        )
        let pending = try await store.pendingNotes(limit: 10)
        #expect(pending.map(\.path) == ["A.md"])
        try await store.close()
    }

    @Test func truncatedNoteScanKeepsRowsItDidNotSee() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")

        try await store.applyScan(
            scan(notes: [note("A.md"), note("B.md")], directories: ["Folder"]),
            scannedAt: Date()
        )
        // The note walk hit its cap: the unseen notes (and folders) must not
        // be treated as deleted.
        try await store.applyScan(
            scan(notes: [note("A.md")], directories: [], notesTruncated: true),
            scannedAt: Date()
        )

        let snapshot = try await store.snapshot()
        #expect(snapshot.notes.map(\.path) == ["A.md", "B.md"])
        #expect(snapshot.directories == ["Folder"])
        try await store.close()
    }

    @Test func removingAVaultDeletesItsDatabase() async throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try WikiMirrorStore(directory: directory, vaultID: "v1")
        try await store.applyScan(scan(notes: [note("A.md")]), scannedAt: Date())
        try await store.close()

        let path = directory.appendingPathComponent("wiki-v1.sqlite").path
        #expect(FileManager.default.fileExists(atPath: path))
        WikiMirrorStore.removeFiles(directory: directory, vaultID: "v1")
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
