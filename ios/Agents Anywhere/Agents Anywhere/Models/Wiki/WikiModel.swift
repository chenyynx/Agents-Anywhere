import Foundation
import Observation

nonisolated struct WikiSection: Identifiable, Equatable, Sendable {
    let folder: String
    let notes: [WikiNoteSummary]

    var id: String { folder }
    var title: String { folder.isEmpty ? "根目录" : folder }
}

/// The Wiki tab's state. One vault is active at a time; the list is grouped by
/// folder and every mutation reloads from the connector so the phone never
/// becomes a second source of truth.
@MainActor @Observable
final class WikiModel {
    private(set) var vaults: [WikiVault]
    private(set) var current: WikiVault?
    private(set) var notes: [WikiNoteSummary] = [] {
        didSet { rebuildDerived() }
    }
    /// Non-markdown files from the same scan. They render in the file tree and
    /// in previews, but never in note counts, the graph or search.
    private(set) var attachments: [WikiAttachmentSummary] = [] {
        didSet { rebuildAttachmentSubtreeCounts() }
    }
    /// Non-markdown files per folder subtree ("folder" and everything below).
    /// Cached with the attachments so counter rows never filter the whole
    /// attachment list inside a view body (tab-switch red line).
    private(set) var attachmentSubtreeCounts: [String: Int] = [:]
    /// True when the attachment walk hit its file cap or failed: the tree is
    /// showing only part of the vault's files.
    private(set) var attachmentsTruncated = false
    /// Latest `.trash` read; nil until the trash screen first loads.
    private(set) var trashSnapshot: WikiTrashSnapshot?
    private(set) var isTrashLoading = false
    private(set) var trashErrorMessage: String?
    /// Uploads are owned by the model so they keep running while the sheet is
    /// dismissed; the sheet only drives and renders them.
    private(set) var uploadItems: [WikiUploadItem] = []
    private(set) var sortOrder: WikiSortOrder
    private(set) var expandedFolders: Set<String> = []
    /// Top-level domain paths in the user's drag order, per vault.
    private(set) var manualOrder: [String] = []
    /// First lines of each loose note, for the home's note cards.
    private(set) var notePreviews: [String: String] = [:]
    private var previewStamps: [String: Date] = [:]
    /// Cached root-page data; rebuilt whenever the scan or the sort order changes.
    private(set) var domainNodes: [WikiTreeNode] = []
    private(set) var looseNotes: [WikiNoteSummary] = []
    private(set) var folderTotal = 0
    /// Folder-only paths from the latest scan (empty folders included), so the
    /// tree can show folders that hold no notes yet.
    private(set) var directoryPaths: [String] = []
    private(set) var isLoading = false
    private(set) var hasLoadedOnce = false
    /// Scan failures only. Action failures (open/save/rename) use
    /// `errorMessage`, so a missing note never paints the home as "sync failed".
    private(set) var scanErrorMessage: String?
    var errorMessage: String?

    /// Change hints from the connector. `revision` changes only after the
    /// debounce window is published, so the note page reacts once per burst.
    private var realtime = WikiRealtimeAccumulator()
    /// Read at each start, not cached in `init`: flipping the kill switch
    /// takes effect the next time the tab becomes visible.
    private var realtimeEnabled: Bool {
        defaults.object(forKey: Self.realtimeKey) as? Bool ?? true
    }
    private var realtimeVisible = false
    private var realtimeTask: Task<Void, Never>?
    private var realtimeFallbackTask: Task<Void, Never>?
    private var realtimeDebounceTask: Task<Void, Never>?
    private var realtimeVaultID: String?
    /// Bumped by every start/stop. A finishing task may only clear the handle
    /// when it is still the current generation (a late 4xx callback after a
    /// restart must not clobber the newer loop).
    private var realtimeGeneration = 0
    /// When off, the tab still refreshes on visits and pull-to-refresh; only
    /// the socket and the 10-minute fallback stop.
    static let realtimeKey = "aa.wiki.realtime.enabled"

    var realtimeRevision: Int { realtime.revision }
    var realtimePaths: [String] { realtime.paths }
    var realtimeResync: Bool { realtime.resync }

    /// Whether the last committed window can alter this note's body or its
    /// backlinks. The note page asks the accumulator instead of re-deriving
    /// the rule, so the tested logic is the one that runs.
    func realtimeAffectsNote(_ path: String) -> Bool {
        realtime.affectsNote(path)
    }

    private let registry: WikiVaultRegistry
    private let defaults: UserDefaults
    private var client: WikiClient?
    /// Local read-only mirror for the current vault. Opened lazily; a mirror
    /// failure only loses offline reading, it never blocks the wiki.
    private var mirror: WikiMirrorStore?
    private var mirrorVaultID: String?
    private var backfillTask: Task<Void, Never>?
    /// Account-scoped so cached note bodies never cross accounts. The view
    /// layer passes a new directory when the signed-in account changes.
    private var mirrorDirectory: URL
    private let mirrorEnabled: Bool
    /// True when the list is showing the mirror because the last scan failed.
    private(set) var isShowingCachedData = false
    static let mirrorKey = "aa.wiki.mirror.enabled"
    /// Last real graph per vault: paints instantly while a fresh walk runs.
    /// `builtAt` lets backlinks tell a cache from before the latest scan, so
    /// they refetch only when links may actually have changed.
    private var graphCache: (vaultID: String, data: WikiGraphData, builtAt: Date)?
    /// Monotonic token for scans. A→B→A switches can otherwise let the first
    /// A scan land after the second one and overwrite fresh data with stale.
    private var scanGeneration = 0
    /// The tab-visible hook used to re-walk the whole vault on every visit.
    /// With a few hundred files that is a per-tab-switch cost; a short window
    /// keeps the list fresh without re-scanning on every switch.
    /// Last completed scan of the current vault; the home footer shows it.
    private(set) var lastScanAt: Date?
    private var lastScanStartedAt: Date?
    /// Payloads and task handles for uploads, keyed by item id. Payloads stay
    /// in memory so retry/keep-both can resend without asking the picker again.
    private var uploadData: [UUID: Data] = [:]
    private var uploadNames: [UUID: String] = [:]
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    /// One token per upload attempt. A cancelled attempt that finishes late
    /// must not overwrite the state of a retry started in the meantime.
    private var uploadGenerations: [UUID: UUID] = [:]
    private var uploadRefreshTask: Task<Void, Never>?
    /// Monotonic token for trash loads; a late snapshot from an older load is
    /// discarded like a stale scan.
    private var trashGeneration = 0

    static let sortKey = "aa.wiki.sortOrder"

    init(
        client: WikiClient?,
        registry: WikiVaultRegistry = WikiVaultRegistry(),
        defaults: UserDefaults = .standard,
        mirrorDirectory: URL = WikiMirrorStore.defaultDirectory
    ) {
        self.client = client
        self.registry = registry
        self.defaults = defaults
        self.mirrorDirectory = mirrorDirectory
        mirrorEnabled = defaults.object(forKey: Self.mirrorKey) as? Bool ?? true
        sortOrder = WikiSortOrder(rawValue: defaults.string(forKey: Self.sortKey) ?? "")
            ?? .nameAscending
        let stored = registry.load()
        vaults = stored
        let lastID = registry.lastVaultID()
        current = stored.first { $0.id == lastID } ?? stored.first
        expandedFolders = Self.loadExpanded(defaults: defaults, vaultID: current?.id)
        manualOrder = Self.loadOrder(defaults: defaults, vaultID: current?.id)
    }

    /// Reattaches the client after sign-in; the view model outlives the
    /// account-scoped services, which are rebuilt on auth changes. A changed
    /// mirror directory means a different account: the old store is closed so
    /// cached bodies can never bleed across accounts.
    func updateClient(_ client: WikiClient?, mirrorDirectory: URL? = nil) {
        if let mirrorDirectory, mirrorDirectory != self.mirrorDirectory {
            // Account switch: drop the previous account's list and scan state
            // before anything can read the new (empty) mirror bucket.
            self.mirrorDirectory = mirrorDirectory
            stopRealtime()
            scanGeneration += 1
            isLoading = false
            directoryPaths = []
            notes = []
            attachments = []
            attachmentsTruncated = false
            trashSnapshot = nil
            cancelAllUploads()
            hasLoadedOnce = false
            scanErrorMessage = nil
            isShowingCachedData = false
            lastScanAt = nil
            lastScanStartedAt = nil
            Task { [weak self] in await self?.closeMirror() }
        }
        self.client = client
        if client == nil {
            // Signing out must also invalidate a scan that is still in flight,
            // or its result repaints the wiki after the account is gone.
            stopRealtime()
            scanGeneration += 1
            isLoading = false
            directoryPaths = []
            notes = []
            attachments = []
            attachmentsTruncated = false
            trashSnapshot = nil
            cancelAllUploads()
            isShowingCachedData = false
            Task { [weak self] in await self?.closeMirror() }
        } else if realtimeVisible {
            // A rebuilt client (sign-in, account or server change) owns a new
            // socket stack; the old loop must not keep the previous account's
            // connection alive.
            restartRealtime()
        }
    }

    // MARK: - View preferences

    private static func expandedKey(_ vaultID: String) -> String {
        "aa.wiki.expanded." + vaultID
    }

    private static func loadExpanded(defaults: UserDefaults, vaultID: String?) -> Set<String> {
        guard let vaultID else { return [] }
        return Set(defaults.stringArray(forKey: expandedKey(vaultID)) ?? [])
    }

    private static func orderKey(_ vaultID: String) -> String {
        "aa.wiki.order." + vaultID
    }

    private static func loadOrder(defaults: UserDefaults, vaultID: String?) -> [String] {
        guard let vaultID else { return [] }
        return defaults.stringArray(forKey: orderKey(vaultID)) ?? []
    }

    private func loadExpandedForCurrent() {
        expandedFolders = Self.loadExpanded(defaults: defaults, vaultID: current?.id)
    }

    private func loadOrderForCurrent() {
        manualOrder = Self.loadOrder(defaults: defaults, vaultID: current?.id)
    }

    private func persistExpanded() {
        guard let id = current?.id else { return }
        defaults.set(Array(expandedFolders).sorted(), forKey: Self.expandedKey(id))
    }

    private func rebuildDerived() {
        // The whole tree is built once per scan, not per view body. The visible
        // wiki tab stays mounted while the user is in Chat, and the shell
        // re-evaluates offscreen bodies on every tab switch; a per-body tree or
        // sort here is exactly the 2026-11-26 tab-lag bug.
        var nodes = WikiTree.nodes(
            notes: notes,
            base: "",
            sort: sortOrder,
            directories: directoryPaths
        )
        if sortOrder == .manual, !manualOrder.isEmpty {
            let byPath = Dictionary(uniqueKeysWithValues: nodes.map { ($0.path, $0) })
            var ordered: [WikiTreeNode] = []
            var seen = Set<String>()
            for path in manualOrder {
                if let node = byPath[path], seen.insert(path).inserted {
                    ordered.append(node)
                }
            }
            for node in nodes where seen.insert(node.path).inserted {
                ordered.append(node)
            }
            nodes = ordered
        }
        domainNodes = nodes
        looseNotes = sortOrder.notes(notes.filter { $0.folder.isEmpty })
        // Same denominator as the cards and the domain header: folders that
        // exist in the tree, including intermediate path-only folders. The
        // vault root is not a folder.
        folderTotal = domainNodes.count + domainNodes.reduce(0) { $0 + $1.folderCount }
    }

    /// Counts attachments for every folder and each of its ancestors, so a
    /// folder row can say "N 个文件" without walking the attachment list.
    private func rebuildAttachmentSubtreeCounts() {
        var counts: [String: Int] = [:]
        for attachment in attachments {
            counts["", default: 0] += 1
            var folder = attachment.folder
            while !folder.isEmpty {
                counts[folder, default: 0] += 1
                guard let slash = folder.lastIndex(of: "/") else {
                    folder = ""
                    break
                }
                folder = String(folder[..<slash])
            }
        }
        attachmentSubtreeCounts = counts
    }

    /// Applies a drag order and switches the visible sort to "自定义顺序".
    func setManualOrder(_ paths: [String]) {
        manualOrder = paths
        if let id = current?.id {
            defaults.set(paths, forKey: Self.orderKey(id))
        }
        if sortOrder != .manual {
            sortOrder = .manual
            defaults.set(sortOrder.rawValue, forKey: Self.sortKey)
        }
        rebuildDerived()
    }

    func setSortOrder(_ order: WikiSortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        defaults.set(order.rawValue, forKey: Self.sortKey)
        rebuildDerived()
    }

    func cachedGraphData() -> WikiGraphData? {
        guard let current, graphCache?.vaultID == current.id else { return nil }
        return graphCache?.data
    }

    /// One directory-aware scan + link parse for the relationship graph.
    func graphData() async throws -> WikiGraphData {
        guard let vault = current, let client else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The workspace directory is unavailable.")
            )
        }
        let data = try await client.graph(vault)
        graphCache = (vault.id, data, Date())
        return data
    }

    /// Backlink notes for one note. Answers from the cached link index, and
    /// pays for one `fs.walk includeLinks` only when there is no cache or the
    /// latest scan is newer than it. A failed walk keeps whatever cache exists
    /// (the note page already reports its own load errors).
    func loadBacklinkNodes(for path: String) async -> [WikiGraphNode] {
        if let cached = graphCache, cached.vaultID == current?.id,
           lastScanAt.map({ cached.builtAt >= $0 }) ?? true {
            return cached.data.inboundNodes(for: path)
        }
        if let data = try? await graphData() {
            return data.inboundNodes(for: path)
        }
        return cachedGraphData()?.inboundNodes(for: path) ?? []
    }

    func toggleFolder(_ path: String) {
        guard !path.isEmpty else { return }
        if expandedFolders.contains(path) {
            expandedFolders.remove(path)
        } else {
            expandedFolders.insert(path)
        }
        persistExpanded()
    }

    /// Opens every descendant folder. `includeSelf` is for a folder row's
    /// context menu: the row itself must open too, or the action looks dead.
    func expandAll(in folder: String, includeSelf: Bool = false) {
        if includeSelf, !folder.isEmpty {
            expandedFolders.insert(folder)
        }
        let baseParts = folder.isEmpty ? [] : folder.split(separator: "/").map(String.init)
        let prefix = folder.isEmpty ? "" : folder + "/"

        for note in notes {
            guard note.folder == folder || note.folder.hasPrefix(prefix) else { continue }
            let parts = note.folder.split(separator: "/").map(String.init)
            guard parts.count > baseParts.count else { continue }
            var path = folder
            for part in parts.dropFirst(baseParts.count) {
                path = path.isEmpty ? part : path + "/" + part
                expandedFolders.insert(path)
            }
        }
        persistExpanded()
    }

    func collapseAll(in folder: String) {
        if folder.isEmpty {
            expandedFolders.removeAll()
        } else {
            expandedFolders = Set(expandedFolders.filter {
                $0 != folder && !$0.hasPrefix(folder + "/")
            })
        }
        persistExpanded()
    }

    var sections: [WikiSection] {
        let grouped = Dictionary(grouping: notes, by: \.folder)
        return grouped.keys
            .sorted { lhs, rhs in
                if lhs.isEmpty != rhs.isEmpty { return lhs.isEmpty }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            .map { folder in
                WikiSection(
                    folder: folder,
                    notes: grouped[folder, default: []]
                        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                )
            }
    }

    // MARK: - Loading

    func loadIfNeeded() async {
        guard !hasLoadedOnce, let vault = current else { return }
        // Paint the mirror first so a cold start (or an offline launch) shows
        // the vault before the network answers.
        await loadMirror(for: vault)
        guard current?.id == vault.id else { return }
        await refresh()
    }

    /// Called when the Wiki tab comes back to the front. A full refresh is
    /// still available through pull-to-refresh, the ⋯ menu, and retry.
    func refreshIfStale(maxAge: TimeInterval = 10) async {
        if isLoading, let lastScanStartedAt,
           Date().timeIntervalSince(lastScanStartedAt) < 30 {
            return
        }
        if let lastScanAt, Date().timeIntervalSince(lastScanAt) < maxAge { return }
        await refresh()
    }

    /// A freshly created vault is scanned before the agent writes anything;
    /// make the next tab return scan again instead of trusting that snapshot.
    func invalidateScanFreshness() {
        lastScanAt = nil
    }

    func refresh() async {
        guard let client else {
            scanGeneration += 1
            isLoading = false
            directoryPaths = []
            notes = []
            attachments = []
            attachmentsTruncated = false
            trashSnapshot = nil
            scanErrorMessage = String(localized: "Sign in and connect a device first.")
            return
        }
        guard let vault = current else {
            scanGeneration += 1
            isLoading = false
            directoryPaths = []
            notes = []
            attachments = []
            attachmentsTruncated = false
            trashSnapshot = nil
            return
        }

        scanGeneration += 1
        let generation = scanGeneration
        let vaultID = vault.id
        lastScanStartedAt = Date()
        isLoading = true
        defer {
            // Switching vaults, removing the current one, or a newer scan
            // makes this request stale; it must not clear the new spinner.
            if generation == scanGeneration, current?.id == vaultID {
                isLoading = false
            }
        }

        do {
            let scanned = try await client.scan(vault)
            // A slow scan must never paint over a newer one (A→B→A included)
            // or over the vault the user switched to while it was in flight.
            guard generation == scanGeneration, current?.id == vaultID else { return }
            // Set the folder-only paths before the notes so the didSet rebuild
            // sees both at once.
            directoryPaths = scanned.directories
            attachments = scanned.attachments
            attachmentsTruncated = scanned.attachmentsTruncated
            notes = scanned.notes
            hasLoadedOnce = true
            scanErrorMessage = nil
            isShowingCachedData = false
            // Only a completed scan counts as fresh; a cancellation or failure
            // must not make the next tab visit skip its retry.
            lastScanAt = Date()
            updateVaultCounts(noteCount: scanned.notes.count, vaultID: vaultID)
            await persistScan(scanned, vaultID: vaultID, generation: generation)
        } catch {
            guard !Self.isCancellation(error),
                  generation == scanGeneration,
                  current?.id == vaultID
            else { return }
            scanErrorMessage = "检查设备连接后重试。"
            // Keep the mirror on screen instead of blanking the wiki; the
            // footer says the list is cached.
            if !notes.isEmpty { isShowingCachedData = true }
        }
    }

    /// Keeps the registry's cached counts in step with the current scan so the
    /// title menu can show "N 篇 · M 个文件夹" for every vault.
    private func updateVaultCounts(noteCount: Int, vaultID: String) {
        guard let index = vaults.firstIndex(where: { $0.id == vaultID }) else { return }
        let folderCount = folderTotal
        guard vaults[index].noteCount != noteCount || vaults[index].folderCount != folderCount
        else { return }
        vaults[index].noteCount = noteCount
        vaults[index].folderCount = folderCount
        registry.save(vaults)
        if current?.id == vaultID {
            current = vaults[index]
        }
    }

    /// SwiftUI cancels in-flight connector calls when the tab is hidden or the
    /// client is rebuilt; that is not a user-facing failure.
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private func report(_ error: Error) {
        guard !Self.isCancellation(error) else { return }
        errorMessage = error.localizedDescription
    }

    /// File operations go through the connector's fs surface; its messages
    /// (and offline/exists failures) get the shared readable mapping.
    private func reportFileError(_ error: Error) {
        guard !Self.isCancellation(error) else { return }
        errorMessage = WikiFileErrorMapping.message(for: error)
    }

    func open(_ vault: WikiVault) async {
        guard vault.id != current?.id else { return }
        await closeMirror()
        current = vault
        registry.saveLastVaultID(vault.id)
        loadExpandedForCurrent()
        loadOrderForCurrent()
        notePreviews = [:]
        previewStamps = [:]
        directoryPaths = []
        notes = []
        attachments = []
        attachmentsTruncated = false
        trashSnapshot = nil
        cancelAllUploads()
        hasLoadedOnce = false
        errorMessage = nil
        scanErrorMessage = nil
        isShowingCachedData = false
        lastScanAt = nil
        lastScanStartedAt = nil
        await loadMirror(for: vault)
        await refresh()
        if realtimeVisible { restartRealtime() }
    }

    // MARK: - Vaults

    func addVault(
        connectorId: String,
        name: String,
        root: String,
        template: WikiTemplate
    ) async -> WikiVault? {
        guard let client else {
            errorMessage = String(localized: "Sign in and connect a device first.")
            return nil
        }
        let trimmedRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRoot = trimmedRoot.isEmpty ? "~/AgentsAnywhere/wiki" : trimmedRoot
        if let existing = vaults.first(where: {
            $0.connectorId == connectorId && $0.root == resolvedRoot
        }) {
            await closeMirror()
            current = existing
            registry.saveLastVaultID(existing.id)
            loadExpandedForCurrent()
            loadOrderForCurrent()
            notePreviews = [:]
            previewStamps = [:]
            directoryPaths = []
            notes = []
            attachments = []
            attachmentsTruncated = false
            trashSnapshot = nil
            cancelAllUploads()
            hasLoadedOnce = false
            scanErrorMessage = nil
            isShowingCachedData = false
            lastScanAt = nil
            lastScanStartedAt = nil
            await loadMirror(for: existing)
            await refresh()
            if realtimeVisible { restartRealtime() }
            return existing
        }
        let vault = WikiVault(
            id: UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? String(localized: "My Wiki")
                : name.trimmingCharacters(in: .whitespacesAndNewlines),
            connectorId: connectorId,
            root: trimmedRoot.isEmpty ? "~/AgentsAnywhere/wiki" : trimmedRoot,
            template: template.rawValue,
            createdAt: Date()
        )

        do {
            try await client.scaffold(vault, template: template)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }

        vaults.append(vault)
        registry.save(vaults)
        registry.saveLastVaultID(vault.id)
        await closeMirror()
        current = vault
        loadExpandedForCurrent()
        loadOrderForCurrent()
        notePreviews = [:]
        previewStamps = [:]
        directoryPaths = []
        notes = []
        attachments = []
        attachmentsTruncated = false
        trashSnapshot = nil
        cancelAllUploads()
        hasLoadedOnce = false
        scanErrorMessage = nil
        isShowingCachedData = false
        lastScanAt = nil
        lastScanStartedAt = nil
        await refresh()
        if realtimeVisible { restartRealtime() }
        return vault
    }

    /// Removes only the phone-side registry entry; the folder and its files on
    /// the connector are untouched. Removing the current vault moves to the
    /// first remaining one (or leaves the wiki empty) and loads it.
    func removeVault(_ vault: WikiVault) async {
        let wasCurrent = current?.id == vault.id
        vaults.removeAll { $0.id == vault.id }
        registry.save(vaults)
        if wasCurrent {
            // Invalidate any scan still in flight before the first await, or
            // it can repopulate the mirror after the files are deleted.
            scanGeneration += 1
            await closeMirror()
        }
        // Removing any vault drops its cached bodies, not only the current
        // one: otherwise the SQLite file stays readable forever.
        WikiMirrorStore.removeFiles(directory: mirrorDirectory, vaultID: vault.id)
        guard wasCurrent else { return }

        isShowingCachedData = false
        directoryPaths = []
        notes = []
        attachments = []
        attachmentsTruncated = false
        trashSnapshot = nil
        cancelAllUploads()
        hasLoadedOnce = false
        errorMessage = nil
        scanErrorMessage = nil
        lastScanAt = nil
        lastScanStartedAt = nil
        current = vaults.first

        if let current {
            registry.saveLastVaultID(current.id)
            loadExpandedForCurrent()
            loadOrderForCurrent()
            notePreviews = [:]
            previewStamps = [:]
            await loadMirror(for: current)
            await refresh()
            if realtimeVisible { restartRealtime() }
        } else {
            stopRealtime()
            registry.clearLastVaultID()
            expandedFolders = []
            isLoading = false
        }
    }

    // MARK: - Mirror

    /// Opens (or reuses) the mirror for a vault. Best effort: a mirror failure
    /// only loses offline reading.
    private func openMirror(for vault: WikiVault) async -> WikiMirrorStore? {
        // Signed out: the account-scoped mirror must not be readable.
        guard mirrorEnabled, client != nil else { return nil }
        if let mirror, mirrorVaultID == vault.id { return mirror }
        await closeMirror()
        let directory = mirrorDirectory
        let vaultID = vault.id
        let store = await Task.detached(priority: .utility) {
            try? WikiMirrorStore(directory: directory, vaultID: vaultID)
        }.value
        guard let store else { return nil }
        // The vault may have changed while the database was opening: never
        // attach a store to the wrong vault, and close the losing pool.
        guard current?.id == vaultID else {
            try? await store.close()
            return nil
        }
        if mirrorVaultID == vaultID, let existing = mirror {
            try? await store.close()
            return existing
        }
        mirror = store
        mirrorVaultID = vaultID
        return store
    }

    private func closeMirror() async {
        cancelBackfill()
        let store = mirror
        mirror = nil
        mirrorVaultID = nil
        if let store { try? await store.close() }
    }

    /// Paints the last mirror snapshot so a cold start (or an offline launch)
    /// shows the vault before the network answers. This is not a scan:
    /// `lastScanAt` stays untouched so the refresh still runs.
    private func loadMirror(for vault: WikiVault) async {
        let generation = scanGeneration
        guard let mirror = await openMirror(for: vault),
              let snapshot = try? await mirror.snapshot(),
              generation == scanGeneration,
              current?.id == vault.id else { return }
        guard !snapshot.notes.isEmpty
            || !snapshot.attachments.isEmpty
            || !snapshot.directories.isEmpty
        else { return }
        directoryPaths = snapshot.directories
        attachments = snapshot.attachments
        attachmentsTruncated = snapshot.attachmentsTruncated
        notes = snapshot.notes
    }

    /// Writes one completed scan into the mirror, then tops up note bodies in
    /// the background. The UI already painted; this never gates the scan.
    private func persistScan(_ scan: WikiScanResult, vaultID: String, generation: Int) async {
        guard generation == scanGeneration,
              current?.id == vaultID,
              let vault = current,
              let mirror = await openMirror(for: vault) else { return }
        // A newer scan may have started while the mirror was opening; its
        // transaction must land last, not this stale one.
        guard generation == scanGeneration, current?.id == vaultID else { return }
        do {
            try await mirror.applyScan(scan, scannedAt: Date())
        } catch {
            return
        }
        // The apply hopped to the mirror actor; a vault switch or a newer
        // scan in the meantime must not restart the wrong backfill.
        guard generation == scanGeneration, current?.id == vaultID else { return }
        startBackfill(generation: generation)
    }

    private func cancelBackfill() {
        backfillTask?.cancel()
        backfillTask = nil
    }

    /// Fetches mirror text in small batches, newest and root-first. A note
    /// that cannot be read is skipped for the rest of this run (a permanent
    /// error must not block the queue; a transient one is retried by the next
    /// scan). Four consecutive read failures look like an outage, and a local
    /// write failure stops the run instead of hammering the connector with the
    /// same batch.
    private func startBackfill(generation: Int) {
        cancelBackfill()
        guard mirrorEnabled,
              generation == scanGeneration,
              let mirror,
              let client,
              let vault = current else { return }
        backfillTask = Task { [weak self] in
            var failed: Set<String> = []
            var consecutiveFailures = 0
            while !Task.isCancelled {
                let fetchLimit = min(failed.count + 8, 64)
                guard let batch = try? await mirror.pendingNotes(limit: fetchLimit), !batch.isEmpty else { return }
                let rows = batch.filter { !failed.contains($0.path) }
                guard !rows.isEmpty else { return }
                for row in rows.prefix(4) {
                    if Task.isCancelled { return }
                    guard let self,
                          generation == self.scanGeneration,
                          self.current?.id == vault.id else { return }
                    do {
                        let note = try await client.note(vault, path: row.path)
                        do {
                            try await mirror.storeContent(
                                path: row.path,
                                content: note.content,
                                sha256: note.sha256,
                                expectedModified: row.modified,
                                expectedSize: row.size
                            )
                        } catch {
                            // Disk full / DB closed: retrying the same batch
                            // would loop forever. Resume after the next scan.
                            return
                        }
                        consecutiveFailures = 0
                    } catch V2BusinessError.workspaceNoteTooLargeToEdit {
                        do {
                            try await mirror.markSkipped(
                                path: row.path,
                                expectedModified: row.modified,
                                expectedSize: row.size
                            )
                        } catch {
                            return
                        }
                        consecutiveFailures = 0
                    } catch {
                        // Could be offline or a permanently unreadable note:
                        // skip it for this run and keep the rest moving.
                        failed.insert(row.path)
                        consecutiveFailures += 1
                        if consecutiveFailures >= 4 { return }
                    }
                }
            }
        }
    }

    /// The mirror copy of one note. The reader paints it first so a cold page
    /// never waits on the connector for a body that is already local.
    func cachedNote(path: String) async -> WikiNote? {
        guard let vault = current, let mirror = await openMirror(for: vault) else { return nil }
        return try? await mirror.note(path: path)
    }

    /// Stores an opened note's body without claiming a newer stamp than the
    /// scan it was opened from.
    private func writeThroughCachedContent(_ note: WikiNote) {
        guard mirrorEnabled, let stamp = notes.first(where: { $0.path == note.path }) else { return }
        let mirror = self.mirror
        Task {
            try? await mirror?.storeContent(
                path: note.path,
                content: note.content,
                sha256: note.sha256,
                expectedModified: stamp.modified,
                expectedSize: stamp.size
            )
        }
    }

    // MARK: - Realtime

    /// Called by the Wiki tab when it becomes visible or the app returns to
    /// the foreground. Hidden tabs and backgrounded apps keep no socket open.
    func setRealtimeVisible(_ visible: Bool) {
        realtimeVisible = visible
        if visible {
            startRealtimeIfNeeded()
        } else {
            stopRealtime()
        }
    }

    private func startRealtimeIfNeeded() {
        guard realtimeEnabled, realtimeVisible, let client, client.realtime != nil,
              let vault = current
        else {
            stopRealtime()
            return
        }
        // Same vault and a live loop: nothing to do. A different vault (or a
        // rebuilt client after sign-in) goes through `restartRealtime`.
        if realtimeTask != nil, realtimeVaultID == vault.id {
            return
        }
        stopRealtime()
        realtimeGeneration += 1
        let generation = realtimeGeneration
        realtimeVaultID = vault.id
        let clientID = "ios-wiki-\(UUID().uuidString)"
        realtimeTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self, self.realtimeVisible, self.current?.id == vault.id
                else { return }
                do {
                    guard let stream = try await client.updates(vault, clientID: clientID)
                    else {
                        if self.realtimeGeneration == generation {
                            self.realtimeTask = nil
                            self.realtimeVaultID = nil
                        }
                        return
                    }
                    for try await change in stream {
                        guard !Task.isCancelled else { return }
                        // The first frame is `wiki.subscribed`: a frame on the
                        // wire is the only proof the connection works (the
                        // ticket request alone does not attempt the handshake).
                        attempt = 0
                        self.receiveRealtime(change, vaultID: vault.id)
                    }
                    // A finished stream is a dropped socket; fall through to
                    // the backoff and open a fresh one.
                } catch is CancellationError {
                    return
                } catch {
                    // A server that rejects this scope outright (old Server,
                    // deleted connector) will reject every retry: record it
                    // once and stay on the visit/10-minute fallback.
                    if let http = error as? HTTPError, let status = http.statusCode,
                       [400, 404, 422].contains(status) {
                        ClientDiagnosticsLog.shared.record(
                            kind: "wiki.realtime.rejected",
                            detail: ["status": String(status)]
                        )
                        // Allow a later tab visit to retry (e.g. after the
                        // Server is upgraded); the 10-minute fallback keeps
                        // running for this visit.
                        if self.realtimeGeneration == generation {
                            self.realtimeTask = nil
                            self.realtimeVaultID = nil
                        }
                        return
                    }
                    // Other failures: request a new ticket next time. The list
                    // keeps its last scan and reports its own errors.
                }
                guard !Task.isCancelled else { return }
                let delay = Self.realtimeBackoff(attempt)
                attempt += 1
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        startRealtimeFallback(vaultID: vault.id)
    }

    /// Restarts after the account-scoped client is rebuilt, even when the
    /// vault did not change: the old loop still holds the previous client.
    private func restartRealtime() {
        stopRealtime()
        startRealtimeIfNeeded()
    }

    private func stopRealtime() {
        realtimeGeneration += 1
        realtimeTask?.cancel()
        realtimeTask = nil
        realtimeFallbackTask?.cancel()
        realtimeFallbackTask = nil
        realtimeDebounceTask?.cancel()
        realtimeDebounceTask = nil
        realtimeVaultID = nil
        realtime.discardPending()
    }

    private func receiveRealtime(_ event: V2WikiChangeEvent, vaultID: String) {
        guard current?.id == vaultID else { return }
        realtime.receive(event)
        guard realtime.hasPending else { return }
        // Several connector batches can arrive inside one window; they all
        // accumulate into the open one. Not resetting the timer on every
        // event keeps a sustained write stream from starving the refresh.
        guard realtimeDebounceTask == nil else { return }
        realtimeDebounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self else { return }
            self.realtimeDebounceTask = nil
            guard !Task.isCancelled, self.current?.id == vaultID else { return }
            guard self.realtime.commit() else { return }
            await self.refresh()
        }
    }

    /// Backstop for dropped watcher events and network filesystems that do not
    /// emit native notifications: a full scan every ten minutes while open.
    private func startRealtimeFallback(vaultID: String) {
        realtimeFallbackTask?.cancel()
        realtimeFallbackTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                guard let self, !Task.isCancelled, self.realtimeVisible,
                      self.current?.id == vaultID
                else { return }
                await self.refresh()
            }
        }
    }

    private static func realtimeBackoff(_ attempt: Int) -> Int {
        switch attempt {
        case 0: 2
        case 1: 4
        case 2: 8
        case 3: 16
        default: 30
        }
    }

    // MARK: - Loose note previews

    func preview(for path: String) -> String? {
        notePreviews[path]
    }

    /// Fetches the first lines of the root notes for their home cards. Small,
    /// sequential reads; failures leave that card without a preview.
    func loadPreviews(for notes: [WikiNoteSummary]) async {
        guard let client, let vault = current else { return }
        let needsPreview = notes.filter { previewStamps[$0.path] != $0.modified }

        for note in needsPreview {
            guard !Task.isCancelled, current?.id == vault.id else { return }
            if let loaded = try? await client.note(vault, path: note.path) {
                guard current?.id == vault.id else { return }
                notePreviews[note.path] = Self.previewMarkdown(for: loaded)
                previewStamps[note.path] = note.modified
            } else if let cached = await cachedNote(path: note.path) {
                guard current?.id == vault.id else { return }
                notePreviews[note.path] = Self.previewMarkdown(for: cached)
                previewStamps[note.path] = note.modified
            }
        }
    }

    /// The note's opening markdown, frontmatter and duplicate H1 removed.
    /// Rendered as a miniature page by the loose-note card.
    private static func previewMarkdown(for note: WikiNote) -> String {
        let parsed = WikiFrontmatter.parse(note.content)
        let body = WikiLinkParser.strippingTitle(parsed.body, title: note.title)
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(500))
    }

    // MARK: - Notes

    func note(path: String) async -> WikiNote? {
        guard let client, let vault = current else {
            return await cachedNote(path: path)
        }
        do {
            let note = try await client.note(vault, path: path)
            errorMessage = nil
            writeThroughCachedContent(note)
            return note
        } catch {
            // Offline (or a connector hiccup): show the mirror copy read-only
            // rather than a blank page. This is a per-note state: it must not
            // relabel the whole list as offline while the scan is fresh.
            if let cached = await cachedNote(path: path) {
                return cached
            }
            report(error)
            return nil
        }
    }

    /// Editor save. `WikiClient.save` maps a lost `ifMatch` race to
    /// `WikiEditError.stale`; a stale outcome deliberately records no error
    /// (the conflict sheet explains it), while every other failure puts its
    /// readable message in `errorMessage` for the page banner.
    func saveOutcome(path: String, content: String, baseHash: String?) async -> WikiSaveOutcome {
        guard let client, let vault = current else {
            let message = String(localized: "Sign in and connect a device first.")
            errorMessage = message
            return .failed(message)
        }
        do {
            let note = try await client.save(
                vault,
                path: path,
                content: content,
                baseHash: baseHash
            )
            errorMessage = nil
            await refresh()
            writeThroughCachedContent(note)
            return .saved(note)
        } catch {
            if Self.isStaleSave(error) {
                // Try to hand the sheet the freshest device copy; a failed
                // read only means the sheet shows "device unavailable".
                errorMessage = nil
                return .stale(device: await fetchDeviceNote(path: path))
            }
            if Self.isCancellation(error) {
                return .failed(String(localized: "操作已取消。"))
            }
            let message = WikiFileErrorMapping.message(for: error)
            errorMessage = message
            return .failed(message)
        }
    }

    /// Freshest device copy for conflict resolution. Network-first on
    /// purpose: the mirror can be older than the write that just lost the
    /// race, and a conflict must compare against what the device has now.
    /// A failure returns nil and records the readable message; cancellation
    /// stays silent like every other model call.
    func deviceNote(path: String) async -> WikiNote? {
        guard let client, let vault = current else {
            errorMessage = String(localized: "Sign in and connect a device first.")
            return nil
        }
        do {
            let note = try await client.note(vault, path: path)
            errorMessage = nil
            return noteWithScannedModified(note, path: path)
        } catch {
            if Self.isCancellation(error) { return nil }
            errorMessage = WikiFileErrorMapping.message(for: error)
            return nil
        }
    }

    /// "Keep mine": write against the exact device copy the conflict sheet
    /// showed the user. Re-reading a newer hash first would silently overwrite
    /// a change that arrived while the sheet was open; using the sheet's hash
    /// makes that race a second `.stale` instead.
    func saveOverDevice(
        path: String,
        content: String,
        baseHash: String
    ) async -> WikiSaveOutcome {
        await saveOutcome(path: path, content: content, baseHash: baseHash)
    }

    /// Conflict-sheet read that never touches `errorMessage`: the conflict
    /// itself is not an error banner, and a missing device copy is expressed
    /// as `.stale(device: nil)` inside the sheet.
    private func fetchDeviceNote(path: String) async -> WikiNote? {
        guard let client, let vault = current else { return nil }
        guard let note = try? await client.note(vault, path: path) else { return nil }
        return noteWithScannedModified(note, path: path)
    }

    /// `WikiClient.note` only has the read time; the conflict sheet should
    /// show the file's real mtime from the last scan when it is available.
    private func noteWithScannedModified(_ note: WikiNote, path: String) -> WikiNote {
        guard let summary = notes.first(where: { $0.path == path }) else { return note }
        return WikiNote(
            path: note.path,
            title: note.title,
            content: note.content,
            sha256: note.sha256,
            modified: summary.modified,
            isCached: note.isCached
        )
    }

    private static func isStaleSave(_ error: Error) -> Bool {
        if let edit = error as? WikiEditError, edit == .stale { return true }
        return WikiFileErrorMapping.isStale(error)
    }

    func create(
        title: String,
        folder: String = "",
        content: String? = nil
    ) async -> WikiNoteSummary? {
        guard let client, let vault = current else { return nil }
        do {
            let summary = try await client.create(
                vault,
                folder: folder,
                title: title,
                existingPaths: Set(notes.map(\.path)),
                content: content
            )
            notes.append(summary)
            errorMessage = nil
            // Reconcile the mirror immediately: a create followed by a kill
            // must not lose the note from the offline list.
            await refresh()
            return summary
        } catch {
            report(error)
            return nil
        }
    }

    func rename(path: String, to title: String) async -> String? {
        guard let client, let vault = current else { return nil }
        do {
            let newPath = try await client.rename(
                vault,
                path: path,
                to: title,
                existingPaths: Set(notes.map(\.path))
            )
            await refresh()
            return newPath
        } catch {
            report(error)
            return nil
        }
    }

    /// Moves a note, attachment or folder into the trash. Folder deletions
    /// remove every cached child locally before the confirming rescan.
    @discardableResult
    func delete(path: String) async -> Bool {
        guard let client, let vault = current else { return false }
        do {
            try await client.trash(vault, path: path)
            let folderPrefix = path + "/"
            notes.removeAll { $0.path == path || $0.path.hasPrefix(folderPrefix) }
            attachments.removeAll { $0.path == path || $0.path.hasPrefix(folderPrefix) }
            errorMessage = nil
            await refresh()
            return true
        } catch {
            reportFileError(error)
            return false
        }
    }

    // MARK: - File tree operations

    func files(in folder: String) -> [WikiAttachmentSummary] {
        attachments
            .filter { $0.folder == folder }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every vault-relative path the phone knows about, used for conflict
    /// detection before a move, restore or upload.
    var knownPaths: Set<String> {
        Set(notes.map(\.path))
            .union(attachments.map(\.path))
            .union(directoryPaths)
    }

    func existingPaths(in folder: String) -> Set<String> {
        let prefix = folder.isEmpty ? "" : folder + "/"
        return Set(knownPaths.filter { $0.hasPrefix(prefix) || prefix.isEmpty })
    }

    func createFolder(parent: String, name: String) async -> String? {
        guard let client, let vault = current else { return nil }
        do {
            let path = try await client.createFolder(vault, parent: parent, name: name)
            errorMessage = nil
            await refresh()
            return path
        } catch {
            reportFileError(error)
            return nil
        }
    }

    func moveItem(path: String, to folder: String) async -> String? {
        guard let client, let vault = current else { return nil }
        do {
            let destination = try await client.moveItem(vault, path: path, toFolder: folder)
            errorMessage = nil
            await refresh()
            return destination
        } catch {
            reportFileError(error)
            return nil
        }
    }

    func renameItem(path: String, newName: String) async -> String? {
        guard let client, let vault = current else { return nil }
        do {
            let destination = try await client.renameItem(vault, path: path, newName: newName)
            errorMessage = nil
            await refresh()
            return destination
        } catch {
            reportFileError(error)
            return nil
        }
    }

    func attachment(path: String) -> WikiAttachmentSummary? {
        attachments.first { $0.path == path }
    }

    var workspaceFiles: V2WorkspaceFilesService? { client?.files }

    func download(path: String) async throws -> WorkspaceDownloadedFile {
        guard let client, let vault = current else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "Sign in and connect a device first.")
            )
        }
        return try await client.download(vault, path: path)
    }

    // MARK: - Trash

    var trashGroups: [WikiTrashGroup] {
        trashSnapshot?.groups ?? []
    }

    func loadTrash() async {
        guard let client, let vault = current else {
            trashGeneration += 1
            isTrashLoading = false
            trashSnapshot = .empty
            trashErrorMessage = nil
            return
        }
        trashGeneration += 1
        let generation = trashGeneration
        isTrashLoading = true
        trashErrorMessage = nil
        defer {
            if generation == trashGeneration { isTrashLoading = false }
        }
        do {
            let snapshot = try await client.trashSnapshot(vault)
            // A slower, older load must not paint over a newer one or another
            // vault the user switched to while it was in flight.
            guard generation == trashGeneration, current?.id == vault.id else { return }
            trashSnapshot = snapshot
        } catch {
            guard generation == trashGeneration, !Self.isCancellation(error) else { return }
            trashErrorMessage = WikiFileErrorMapping.message(for: error)
        }
    }

    /// Restores the selected entries. `keepBoth` renames a colliding item to
    /// `名字 2.ext` in its original folder; without it a collision fails that
    /// entry only. Returns per-entry failures so the view can list them.
    func restore(_ entries: [WikiTrashEntry], keepBoth: Bool) async -> [WikiTrashFailure] {
        guard let client, let vault = current, !entries.isEmpty else { return [] }
        var failures: [WikiTrashFailure] = []
        // Keep-both must reserve names as it goes: two deletions of the same
        // original path would otherwise both pick `名字 2` and the second
        // restore would fail on the first one's destination.
        var occupied = knownPaths
        for entry in entries {
            let destination = keepBoth
                ? WikiPathName.availablePath(entry.restorePath, existing: occupied)
                : entry.restorePath
            do {
                try await client.restore(vault, entry: entry, destination: destination)
                occupied.insert(destination)
            } catch {
                failures.append(
                    WikiTrashFailure(
                        entry: entry,
                        message: WikiFileErrorMapping.message(for: error)
                    )
                )
            }
        }
        await pruneEmptyTrashBatches()
        await loadTrash()
        await refresh()
        return failures
    }

    func purge(_ entries: [WikiTrashEntry]) async -> [WikiTrashFailure] {
        guard let client, let vault = current, !entries.isEmpty else { return [] }
        var failures: [WikiTrashFailure] = []
        for entry in entries {
            do {
                try await client.purge(vault, entry: entry)
            } catch {
                failures.append(
                    WikiTrashFailure(
                        entry: entry,
                        message: WikiFileErrorMapping.message(for: error)
                    )
                )
            }
        }
        await pruneEmptyTrashBatches()
        await loadTrash()
        await refresh()
        return failures
    }

    /// Empties the trash by deleting each batch folder whole and each legacy
    /// root entry, which is fewer calls than deleting every file.
    func emptyTrash() async -> [WikiTrashFailure] {
        guard current != nil else { return [] }
        guard let snapshot = trashSnapshot, !snapshot.isEmpty else {
            // Still sweep manifest-only batches: they have no visible row and
            // would otherwise be unreachable from the app.
            await pruneEmptyTrashBatches()
            await loadTrash()
            return []
        }
        var targets: [WikiTrashEntry] = []
        var seenBatches = Set<String>()
        for entry in snapshot.entries {
            if let batch = entry.batch {
                guard seenBatches.insert(batch).inserted else { continue }
                targets.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + batch,
                        originalPath: nil,
                        name: batch,
                        kind: .directory,
                        size: nil,
                        deletedAt: entry.deletedAt,
                        batch: batch,
                        isLegacy: false
                    )
                )
            } else {
                targets.append(entry)
            }
        }
        return await purge(targets)
    }

    private func pruneEmptyTrashBatches() async {
        guard let client, let vault = current else { return }
        await client.pruneEmptyTrashBatches(vault)
    }

    /// True when restoring would land on an existing item, or when two
    /// selected entries want the same original path (delete → recreate →
    /// delete again), and the view must ask about keeping both.
    func restoreConflicts(_ entries: [WikiTrashEntry]) -> Bool {
        let existing = knownPaths
        var seen = Set<String>()
        for entry in entries {
            if WikiPathName.isOccupied(entry.restorePath, existing: existing) { return true }
            if !seen.insert(entry.restorePath).inserted { return true }
        }
        return false
    }

    // MARK: - Uploads

    /// Uploads one attachment for the editor and returns its final vault
    /// path. The folder is created first (idempotent) so an empty attachment
    /// folder never fails the upload, and a name the cached tree already knows
    /// becomes `名字 2.ext` before any bytes are sent. A collision that only
    /// the device sees still surfaces through `client.upload`.
    func uploadForEditor(_ file: WikiUploadFile, folder: String) async -> String? {
        guard let client, let vault = current else {
            errorMessage = String(localized: "Sign in and connect a device first.")
            return nil
        }
        do {
            if !folder.isEmpty {
                _ = try await client.files.makeDirectory(
                    connectorId: vault.connectorId,
                    root: vault.root,
                    path: folder
                )
            }
            // `client.upload` trims the name before writing; trim first so the
            // collision check looks at the name the device will actually get.
            //
            // A name the cached tree does not know yet collides only at the
            // final move. Rescan once and retry with the next available name
            // instead of making the user retry the whole picker.
            var retried = false
            while true {
                let name = WikiPathName.availableName(
                    file.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    occupied: WikiPathName.occupiedNames(in: folder, existing: knownPaths)
                )
                do {
                    let path = try await client.upload(
                        vault,
                        folder: folder,
                        name: name,
                        data: file.data
                    )
                    errorMessage = nil
                    // Keep the tree and `knownPaths` in step with the new file
                    // so a second attachment and the note's image resolve
                    // immediately.
                    await refresh()
                    return path
                } catch {
                    guard !retried, WikiFileErrorMapping.isAlreadyExists(error) else {
                        throw error
                    }
                    retried = true
                    await refresh()
                    continue
                }
            }
        } catch {
            if Self.isCancellation(error) { return nil }
            errorMessage = WikiFileErrorMapping.message(for: error)
            return nil
        }
    }

    func enqueueUploads(_ files: [WikiUploadFile], folder: String) {
        for file in files {
            let item = WikiUploadItem(
                id: UUID(),
                name: file.name,
                folder: folder,
                state: .waiting
            )
            uploadItems.append(item)
            uploadData[item.id] = file.data
            uploadNames[item.id] = file.name
            startUpload(item.id)
        }
    }

    func cancelUpload(_ id: UUID) {
        uploadTasks[id]?.cancel()
        uploadTasks[id] = nil
        uploadGenerations[id] = nil
        updateUpload(id) { item in
            if item.state.isActive { item.state = .cancelled }
        }
    }

    func retryUpload(_ id: UUID) {
        guard let item = uploadItems.first(where: { $0.id == id }) else { return }
        switch item.state {
        case .failed, .cancelled:
            startUpload(id)
        case .conflict:
            keepBothForUpload(id)
        case .waiting, .uploading, .done:
            return
        }
    }

    /// Resolves a name clash by uploading under `名字 2.ext` — the same rule
    /// the restore path uses.
    func keepBothForUpload(_ id: UUID) {
        guard let item = uploadItems.first(where: { $0.id == id }) else { return }
        let currentName = uploadNames[id] ?? item.name
        let currentPath = WikiPathName.joined(item.folder, currentName)
        var existing = existingPaths(in: item.folder)
        existing.insert(currentPath)
        let available = WikiPathName.availableName(
            currentName,
            occupied: WikiPathName.occupiedNames(in: item.folder, existing: existing)
        )
        uploadNames[id] = available
        updateUpload(id) { item in
            item.name = available
            item.state = .waiting
        }
        startUpload(id)
    }

    func dismissUpload(_ id: UUID) {
        guard let index = uploadItems.firstIndex(where: { $0.id == id }) else { return }
        guard !uploadItems[index].state.isActive else { return }
        uploadItems.remove(at: index)
        uploadData[id] = nil
        uploadNames[id] = nil
        uploadTasks[id] = nil
        uploadGenerations[id] = nil
    }

    func clearFinishedUploads() {
        for item in uploadItems where !item.state.isActive {
            dismissUpload(item.id)
        }
    }

    var hasActiveUploads: Bool {
        uploadItems.contains { $0.state.isActive }
    }

    private func startUpload(_ id: UUID) {
        guard let client, let vault = current,
              let data = uploadData[id],
              let name = uploadNames[id],
              let folder = uploadItems.first(where: { $0.id == id })?.folder
        else { return }
        let targetPath = WikiPathName.joined(folder, name)
        // The cached tree catches the common name clash before a single byte
        // is sent; the final move still handles a file that appeared since.
        if knownPaths.contains(targetPath)
            || knownPaths.contains(where: { $0.hasPrefix(targetPath + "/") }) {
            finishUpload(id, state: .conflict)
            return
        }
        uploadTasks[id]?.cancel()
        let generation = UUID()
        uploadGenerations[id] = generation
        updateUpload(id) { $0.state = .uploading(progress: 0) }
        let vaultID = vault.id
        let task = Task { [weak self] in
            do {
                _ = try await client.upload(
                    vault,
                    folder: folder,
                    name: name,
                    data: data
                ) { sent in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.current?.id == vaultID,
                              self.uploadGenerations[id] == generation
                        else { return }
                        let total = max(data.count, 1)
                        self.updateUpload(id) {
                            $0.state = .uploading(progress: min(Double(sent) / Double(total), 1))
                        }
                    }
                }
                guard let self, self.current?.id == vaultID else { return }
                self.finishUpload(id, state: .done, generation: generation)
            } catch is CancellationError {
                guard let self else { return }
                self.finishUpload(id, state: .cancelled, generation: generation)
            } catch {
                guard let self, self.current?.id == vaultID else { return }
                if WikiFileErrorMapping.isAlreadyExists(error) {
                    self.finishUpload(id, state: .conflict, generation: generation)
                } else {
                    self.finishUpload(
                        id,
                        state: .failed(WikiFileErrorMapping.message(for: error)),
                        generation: generation
                    )
                }
            }
        }
        uploadTasks[id] = task
    }

    private func finishUpload(
        _ id: UUID,
        state: WikiUploadItem.State,
        generation: UUID? = nil
    ) {
        if let generation, uploadGenerations[id] != generation { return }
        uploadGenerations[id] = nil
        uploadTasks[id] = nil
        updateUpload(id) { $0.state = state }
        if state == .done {
            // A finished upload never needs its bytes again; failures,
            // cancels and conflicts keep them for retry/keep-both.
            uploadData[id] = nil
            scheduleUploadRefresh()
        }
    }

    private func updateUpload(_ id: UUID, _ body: (inout WikiUploadItem) -> Void) {
        guard let index = uploadItems.firstIndex(where: { $0.id == id }) else { return }
        body(&uploadItems[index])
    }

    /// One rescan after a burst of uploads instead of one walk per file.
    private func scheduleUploadRefresh() {
        uploadRefreshTask?.cancel()
        uploadRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    private func cancelAllUploads() {
        for task in uploadTasks.values { task.cancel() }
        uploadTasks.removeAll()
        uploadRefreshTask?.cancel()
        uploadRefreshTask = nil
        uploadItems.removeAll()
        uploadData.removeAll()
        uploadNames.removeAll()
        uploadGenerations.removeAll()
    }

    // MARK: - Lookup

    /// Finds a folder inside the cached tree. Every folder page was opened from
    /// a node in that tree, so the path always resolves; a folder that vanished
    /// after a rename simply yields an empty page.
    func node(at folder: String) -> WikiTreeNode? {
        guard !folder.isEmpty else { return nil }
        let parts = folder.split(separator: "/").map(String.init)
        guard let first = parts.first,
              var node = domainNodes.first(where: { $0.name == first })
        else { return nil }
        for part in parts.dropFirst() {
            guard let child = node.children.first(where: { $0.name == part }) else { return nil }
            node = child
        }
        return node
    }

    func tree(in folder: String) -> [WikiTreeNode] {
        node(at: folder)?.children ?? []
    }

    func directNotes(in folder: String) -> [WikiNoteSummary] {
        node(at: folder)?.notes ?? []
    }

    func subtreeNoteCount(in folder: String) -> Int {
        node(at: folder)?.noteCount ?? 0
    }

    func subtreeFolderCount(in folder: String) -> Int {
        node(at: folder)?.folderCount ?? 0
    }

    /// Non-markdown files in `folder` and everything below it.
    func subtreeAttachmentCount(in folder: String) -> Int {
        attachmentSubtreeCounts[folder] ?? 0
    }

    func search(_ query: String) -> [WikiNoteSummary] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return notes.filter {
            $0.title.localizedCaseInsensitiveContains(needle)
                || $0.path.localizedCaseInsensitiveContains(needle)
        }
    }

    func resolveTarget(_ target: String) -> WikiNoteSummary? {
        let normalized = WikiLinkParser.normalizeTarget(target)
        guard !normalized.isEmpty else { return nil }
        return notes.first { WikiLinkParser.normalizeTarget($0.path) == normalized }
            ?? notes.first { $0.title.lowercased() == normalized }
    }

    /// Resolves an attachment target from `![[...]]` or a file link. A
    /// vault-relative path wins; a bare file name matches only when exactly
    /// one attachment carries it, and a directory never resolves.
    func resolveAttachment(_ target: String) -> WikiAttachmentSummary? {
        Self.matchAttachment(
            target,
            attachments: attachments,
            directories: directoryPaths
        )
    }

    /// Pure matcher behind `resolveAttachment`: no vault or connector state,
    /// so the path-first / unique-name rules are unit-testable.
    nonisolated static func matchAttachment(
        _ target: String,
        attachments: [WikiAttachmentSummary],
        directories: [String]
    ) -> WikiAttachmentSummary? {
        let normalized = WikiLinkParser.normalizeTarget(target)
        guard !normalized.isEmpty else { return nil }
        if let byPath = attachments.first(where: {
            !directories.contains($0.path)
                && WikiLinkParser.normalizeTarget($0.path) == normalized
        }) {
            return byPath
        }
        let byName = attachments.filter {
            !directories.contains($0.path)
                && WikiLinkParser.normalizeTarget($0.name) == normalized
        }
        guard byName.count == 1 else { return nil }
        return byName[0]
    }
}
