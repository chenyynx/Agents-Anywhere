import Foundation

/// Main-actor facade for the Settings cache page. The store is an actor and
/// owns all database work; this type only sequences the calls.
@MainActor
final class LocalCacheService {
    private let store: V2LocalStore
    /// The attachment image originals: a separate fixed-size LRU
    /// (`AttachmentImageCache.defaultByteLimit`), not part of the session
    /// cache limit, but shown on the cache page and cleared with it.
    private let images: AttachmentImageCache?

    init(store: V2LocalStore, images: AttachmentImageCache? = nil) {
        self.store = store
        self.images = images
    }

    func usage() async -> LocalCacheUsage {
        await store.cacheUsage()
    }

    /// The image cache's fixed ceiling.
    var imageByteLimit: Int64 {
        Int64(images?.byteLimit ?? AttachmentImageCache.defaultByteLimit)
    }

    /// Bytes the image cache holds on disk, read off the main actor.
    func imageUsage() async -> Int64 {
        guard let directory = images?.directory else { return 0 }
        return await Task.detached(priority: .utility) {
            AttachmentImageCache.diskBytes(in: directory)
        }.value
    }

    /// Persists the choice, then enforces it immediately.
    func setLimit(_ limit: LocalCacheLimit) async -> LocalCacheUsage {
        LocalCachePolicy.set(limit)
        return await store.enforceCacheLimit()
    }

    /// Removes cached rows/activity/previews and the image originals;
    /// drafts, queued messages and pinned sessions stay.
    func clearCache() async -> LocalCacheUsage {
        images?.clear()
        return await store.clearCache()
    }
}
