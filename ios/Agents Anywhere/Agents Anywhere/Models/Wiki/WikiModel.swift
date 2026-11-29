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
    private(set) var sortOrder: WikiSortOrder
    private(set) var expandedFolders: Set<String> = []
    /// Cached root-page data; rebuilt whenever the scan or the sort order changes.
    private(set) var domainNodes: [WikiTreeNode] = []
    private(set) var looseNotes: [WikiNoteSummary] = []
    private(set) var folderTotal = 0
    private(set) var isLoading = false
    private(set) var hasLoadedOnce = false
    /// Scan failures only. Action failures (open/save/rename) use
    /// `errorMessage`, so a missing note never paints the home as "sync failed".
    private(set) var scanErrorMessage: String?
    var errorMessage: String?

    private let registry: WikiVaultRegistry
    private let defaults: UserDefaults
    private var client: WikiClient?
    /// Monotonic token for scans. A→B→A switches can otherwise let the first
    /// A scan land after the second one and overwrite fresh data with stale.
    private var scanGeneration = 0
    /// The tab-visible hook used to re-walk the whole vault on every visit.
    /// With a few hundred files that is a per-tab-switch cost; a short window
    /// keeps the list fresh without re-scanning on every switch.
    private var lastScanAt: Date?
    private var lastScanStartedAt: Date?

    static let sortKey = "aa.wiki.sortOrder"

    init(
        client: WikiClient?,
        registry: WikiVaultRegistry = WikiVaultRegistry(),
        defaults: UserDefaults = .standard
    ) {
        self.client = client
        self.registry = registry
        self.defaults = defaults
        sortOrder = WikiSortOrder(rawValue: defaults.string(forKey: Self.sortKey) ?? "")
            ?? .nameAscending
        let stored = registry.load()
        vaults = stored
        let lastID = registry.lastVaultID()
        current = stored.first { $0.id == lastID } ?? stored.first
        expandedFolders = Self.loadExpanded(defaults: defaults, vaultID: current?.id)
    }

    /// Reattaches the client after sign-in; the view model outlives the
    /// account-scoped services, which are rebuilt on auth changes.
    func updateClient(_ client: WikiClient?) {
        self.client = client
        if client == nil {
            // Signing out must also invalidate a scan that is still in flight,
            // or its result repaints the wiki after the account is gone.
            scanGeneration += 1
            isLoading = false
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

    private func loadExpandedForCurrent() {
        expandedFolders = Self.loadExpanded(defaults: defaults, vaultID: current?.id)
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
        domainNodes = WikiTree.nodes(notes: notes, base: "", sort: sortOrder)
        looseNotes = sortOrder.notes(notes.filter { $0.folder.isEmpty })
        // Same denominator as the cards and the domain header: folders that
        // exist in the tree, including intermediate path-only folders. The
        // vault root is not a folder.
        folderTotal = domainNodes.count + domainNodes.reduce(0) { $0 + $1.folderCount }
    }

    func setSortOrder(_ order: WikiSortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        defaults.set(order.rawValue, forKey: Self.sortKey)
        rebuildDerived()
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
        guard !hasLoadedOnce, current != nil else { return }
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
            notes = []
            scanErrorMessage = String(localized: "Sign in and connect a device first.")
            return
        }
        guard let vault = current else {
            scanGeneration += 1
            isLoading = false
            notes = []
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
            notes = scanned
            hasLoadedOnce = true
            scanErrorMessage = nil
            // Only a completed scan counts as fresh; a cancellation or failure
            // must not make the next tab visit skip its retry.
            lastScanAt = Date()
        } catch {
            guard !Self.isCancellation(error),
                  generation == scanGeneration,
                  current?.id == vaultID
            else { return }
            scanErrorMessage = "检查设备连接后重试。"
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

    func open(_ vault: WikiVault) async {
        guard vault.id != current?.id else { return }
        current = vault
        registry.saveLastVaultID(vault.id)
        loadExpandedForCurrent()
        notes = []
        hasLoadedOnce = false
        errorMessage = nil
        scanErrorMessage = nil
        await refresh()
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
            current = existing
            registry.saveLastVaultID(existing.id)
            loadExpandedForCurrent()
            notes = []
            hasLoadedOnce = false
            scanErrorMessage = nil
            await refresh()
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
        current = vault
        loadExpandedForCurrent()
        notes = []
        hasLoadedOnce = false
        scanErrorMessage = nil
        await refresh()
        return vault
    }

    /// Removes only the phone-side registry entry; the folder and its files on
    /// the connector are untouched. Removing the current vault moves to the
    /// first remaining one (or leaves the wiki empty) and loads it.
    func removeVault(_ vault: WikiVault) async {
        let wasCurrent = current?.id == vault.id
        vaults.removeAll { $0.id == vault.id }
        registry.save(vaults)
        guard wasCurrent else { return }

        notes = []
        hasLoadedOnce = false
        errorMessage = nil
        scanErrorMessage = nil
        current = vaults.first

        if let current {
            registry.saveLastVaultID(current.id)
            loadExpandedForCurrent()
            await refresh()
        } else {
            registry.clearLastVaultID()
            expandedFolders = []
            isLoading = false
        }
    }

    // MARK: - Notes

    func note(path: String) async -> WikiNote? {
        guard let client, let vault = current else { return nil }
        do {
            return try await client.note(vault, path: path)
        } catch {
            report(error)
            return nil
        }
    }

    func save(path: String, content: String, baseHash: String?) async -> WikiNote? {
        guard let client, let vault = current else { return nil }
        do {
            let note = try await client.save(vault, path: path, content: content, baseHash: baseHash)
            errorMessage = nil
            await refresh()
            return note
        } catch {
            report(error)
            return nil
        }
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

    func delete(path: String) async {
        guard let client, let vault = current else { return }
        do {
            try await client.trash(vault, path: path)
            notes.removeAll { $0.path == path }
            errorMessage = nil
        } catch {
            report(error)
        }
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
}
