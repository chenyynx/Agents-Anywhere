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
    private(set) var notes: [WikiNoteSummary] = []
    private(set) var isLoading = false
    private(set) var hasLoadedOnce = false
    var errorMessage: String?

    private let registry: WikiVaultRegistry
    private var client: WikiClient?

    init(client: WikiClient?, registry: WikiVaultRegistry = WikiVaultRegistry()) {
        self.client = client
        self.registry = registry
        let stored = registry.load()
        vaults = stored
        let lastID = registry.lastVaultID()
        current = stored.first { $0.id == lastID } ?? stored.first
    }

    /// Reattaches the client after sign-in; the view model outlives the
    /// account-scoped services, which are rebuilt on auth changes.
    func updateClient(_ client: WikiClient?) {
        self.client = client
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

    func refresh() async {
        guard let client else {
            notes = []
            errorMessage = String(localized: "Sign in and connect a device first.")
            return
        }
        guard let vault = current else {
            notes = []
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            notes = try await client.scan(vault)
            hasLoadedOnce = true
            errorMessage = nil
        } catch {
            guard !Self.isCancellation(error) else { return }
            errorMessage = "检查设备连接后重试。"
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
        notes = []
        hasLoadedOnce = false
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
            notes = []
            hasLoadedOnce = false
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
        notes = []
        hasLoadedOnce = false
        await refresh()
        return vault
    }

    func removeVault(_ vault: WikiVault) {
        vaults.removeAll { $0.id == vault.id }
        registry.save(vaults)
        if current?.id == vault.id {
            current = vaults.first
            if let current { registry.saveLastVaultID(current.id) }
            notes = []
            hasLoadedOnce = false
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
