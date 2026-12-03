import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct LocalCacheStoreTests {
    @Test func clearCacheKeepsTheDraftAndDropsRows() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-cache-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport())
        let data = V2SessionData(snapshot: try snapshot(items: (1...10).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        let session = probe.session(id: "session")
        session.draft = "keep my draft"
        await store.saveSession(V2SessionArchive(data: data, model: session))

        let usage = await store.clearCache()
        #expect(usage.bytes == 0)
        let restored = await store.restoreSession("session")
        #expect(restored?.items.isEmpty == true)
        #expect(restored?.archive.hasOlderItems == true)
        #expect(restored?.archive.draft == "keep my draft")

        probe.reset()
        await store.close(removing: true)
    }

    /// The image originals are their own fixed-size cache: shown on the cache
    /// page and cleared by "Clear cache" together with the session rows.
    @Test func clearCacheAlsoClearsTheImageCache() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-cache-images-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let images = AttachmentImageCache(directory: url.appendingPathComponent("images"))
        let key = AttachmentImageCache.Key(source: .sha256, value: "abc",
                                           digest: AttachmentImageCache.digest("abc"))
        images.store(Data(repeating: 0x41, count: 4_096), for: key, fileExtension: "png")
        let store = V2LocalStore(directory: url.appendingPathComponent("store"),
                                 timelineDatabaseEnabled: true)
        let service = LocalCacheService(store: store, images: images)
        #expect(service.imageByteLimit == Int64(AttachmentImageCache.defaultByteLimit))
        #expect(await service.imageUsage() == 4_096)

        _ = await service.clearCache()
        #expect(await service.imageUsage() == 0)
        #expect(!images.contains(key))
        await store.close(removing: true)
    }

    @Test func pinnedSessionsSurviveTheBudgetTrim() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-cache-pin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport())
        let data = V2SessionData(snapshot: try snapshot(items: (1...5).map {
            try itemObject(id: "item-\($0)", order: $0)
        }))
        await store.saveSession(V2SessionArchive(data: data, model: probe.session(id: "session")))
        await store.updatePinned(["session": true])

        let evicted = await store.trimCache(to: 0)
        #expect(evicted.isEmpty)
        let restored = await store.restoreSession("session")
        #expect(restored?.items.count == 5)

        probe.reset()
        await store.close(removing: true)
    }

    /// The row store is the only on-disk home: an evicted session keeps its
    /// metadata in the database, and no JSON file is written for it —
    /// neither on save nor on eviction. A session with a saved draft is not
    /// evicted at all.
    @Test func trimKeepsEvictedMetadataInTheDatabaseAndWritesNoJSON() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-cache-trim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = V2LocalStore(directory: url, timelineDatabaseEnabled: true)
        let probe = repository(transport: TestHTTPTransport())
        for id in ["a", "b", "drafted"] {
            let data = V2SessionData(snapshot: try snapshot(id: id, items: (1...5).map {
                try itemObject(id: "\(id)-\($0)", sessionID: id, order: $0)
            }))
            let session = probe.session(id: id)
            if id == "drafted" { session.draft = "keep my draft" }
            await store.saveSession(V2SessionArchive(data: data, model: session))
        }
        func jsonFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: url.path)
                .filter { $0.hasPrefix("session-") || $0.hasPrefix("state-") }
        }
        #expect(try jsonFiles().isEmpty)

        let evicted = await store.trimCache(to: 0)
        #expect(Set(evicted) == Set(["a", "b"]))
        #expect(try jsonFiles().isEmpty)
        for id in ["a", "b"] {
            let restored = await store.restoreSession(id)
            #expect(restored?.items.isEmpty == true)
            #expect(restored?.archive.hasOlderItems == true)
            #expect(restored?.archive.session.id == id)
        }
        let drafted = await store.restoreSession("drafted")
        #expect(drafted?.items.count == 5)
        #expect(drafted?.archive.draft == "keep my draft")

        probe.reset()
        await store.close(removing: true)
    }
}
