import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct WikiModelTests {
    private func defaults() -> (UserDefaults, String) {
        let name = "aa-wiki-model-tests-" + UUID().uuidString
        return (UserDefaults(suiteName: name)!, name)
    }

    private func vault(_ id: String, _ name: String) -> WikiVault {
        WikiVault(
            id: id,
            name: name,
            connectorId: "c1",
            root: "~/Wiki/\(name)",
            template: WikiTemplate.notes.rawValue,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func makeModel(
        defaults: UserDefaults,
        vaults: [WikiVault],
        current: String
    ) -> WikiModel {
        let registry = WikiVaultRegistry(defaults: defaults)
        registry.save(vaults)
        registry.saveLastVaultID(current)
        // Keep the mirror out of the real Application Support: removing a
        // vault deletes its mirror files, and a test must not touch the
        // developer's (or runner's) actual cache.
        let mirror = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-wiki-model-mirror-" + UUID().uuidString, isDirectory: true)
        return WikiModel(
            client: nil,
            registry: registry,
            defaults: defaults,
            mirrorDirectory: mirror
        )
    }

    @Test func sortOrderSurvivesRelaunch() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }

        let first = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")
        #expect(first.sortOrder == .nameAscending)
        first.setSortOrder(.modifiedNewest)

        let second = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")
        #expect(second.sortOrder == .modifiedNewest)
    }

    @Test func expandedFoldersAreRememberedPerVault() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }

        let v1 = vault("v1", "One")
        let v2 = vault("v2", "Two")
        let first = makeModel(defaults: store, vaults: [v1, v2], current: "v1")
        first.toggleFolder("A/B")
        #expect(first.expandedFolders.contains("A/B"))

        let reopened = makeModel(defaults: store, vaults: [v1, v2], current: "v1")
        #expect(reopened.expandedFolders.contains("A/B"))

        // Another vault must not inherit the first vault's tree state.
        let other = makeModel(defaults: store, vaults: [v1, v2], current: "v2")
        #expect(other.expandedFolders.isEmpty)
    }

    @Test func expandAllCanOpenTheFolderItself() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }

        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")
        model.expandAll(in: "A/B", includeSelf: true)
        #expect(model.expandedFolders.contains("A/B"))

        model.collapseAll(in: "A")
        #expect(!model.expandedFolders.contains("A/B"))
    }

    @Test func removingTheCurrentVaultMovesToTheNextOne() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }

        let v1 = vault("v1", "One")
        let v2 = vault("v2", "Two")
        let registry = WikiVaultRegistry(defaults: store)
        let model = makeModel(defaults: store, vaults: [v1, v2], current: "v1")

        await model.removeVault(v1)

        #expect(model.current?.id == "v2")
        #expect(registry.load().map(\.id) == ["v2"])
        #expect(store.string(forKey: WikiVaultRegistry.lastVaultKey) == "v2")
    }
}
