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

    // The editor entry points below are exercised on the no-client guard:
    // they must fail with the sign-in copy and leave the model consistent,
    // without any transport or mocked connector.

    @Test func saveOutcomeWithoutAClientReportsTheFailure() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")

        let outcome = await model.saveOutcome(path: "A.md", content: "# A", baseHash: nil)

        guard case let .failed(message) = outcome else {
            Issue.record("expected .failed when no client is signed in")
            return
        }
        #expect(message == "Sign in and connect a device first.")
        #expect(model.errorMessage == message)
    }

    @Test func deviceNoteWithoutAClientReportsTheFailure() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")

        let note = await model.deviceNote(path: "A.md")

        #expect(note == nil)
        #expect(model.errorMessage == "Sign in and connect a device first.")
    }

    @Test func saveOverDeviceWithoutAClientReportsTheFailure() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")

        let outcome = await model.saveOverDevice(
            path: "A.md",
            content: "# A",
            baseHash: "sheet-sha"
        )

        guard case let .failed(message) = outcome else {
            Issue.record("expected .failed when no client is signed in")
            return
        }
        #expect(message == "Sign in and connect a device first.")
        #expect(model.errorMessage == message)
    }

    @Test func uploadForEditorWithoutAClientReportsTheFailure() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")

        let path = await model.uploadForEditor(
            WikiUploadFile(name: "图.png", data: Data([0x01])),
            folder: "附件"
        )

        #expect(path == nil)
        #expect(model.errorMessage == "Sign in and connect a device first.")
    }

    @Test func attachmentMatchingPrefersExactPathsAndFallsBackOnlyWhenUnique() {
        let modified = Date(timeIntervalSince1970: 0)
        let folderImage = WikiAttachmentSummary(
            path: "附件/图.png",
            name: "图.png",
            size: 1,
            modified: modified
        )
        let otherImage = WikiAttachmentSummary(
            path: "其他/图.png",
            name: "图.png",
            size: 2,
            modified: modified
        )

        #expect(
            WikiModel.matchAttachment(
                "附件/图.png",
                attachments: [folderImage, otherImage],
                directories: []
            ) == folderImage
        )
        // Case differences do not matter; the path still resolves.
        #expect(
            WikiModel.matchAttachment(
                "附件/图.PNG",
                attachments: [folderImage, otherImage],
                directories: []
            ) == folderImage
        )
        // A bare name is ambiguous when two folders hold it.
        #expect(
            WikiModel.matchAttachment(
                "图.png",
                attachments: [folderImage, otherImage],
                directories: []
            ) == nil
        )
        #expect(
            WikiModel.matchAttachment(
                "图.png",
                attachments: [folderImage],
                directories: []
            ) == folderImage
        )
        // A folder path never resolves to an attachment.
        #expect(
            WikiModel.matchAttachment(
                "附件/图.png",
                attachments: [folderImage],
                directories: ["附件/图.png"]
            ) == nil
        )
        #expect(
            WikiModel.matchAttachment(
                "",
                attachments: [folderImage],
                directories: []
            ) == nil
        )
    }

    // MARK: - Editor save outcomes

    private func editingClient(_ http: TestHTTPTransport) -> WikiClient {
        WikiClient(
            files: V2WorkspaceFilesService(
                connectorAPI: V2ConnectorAPI(transport: http),
                serverURL: URL(string: "https://example.test")!
            )
        )
    }

    private func emptyWalkResponse() -> Data {
        Data(
            #"{"ok":true,"result":{"path":"/v","files":[],"truncated":false}}"#.utf8
        )
    }

    private func writeResponse(sha: String) -> Data {
        Data(
            #"{"ok":true,"result":{"path":"/v/A.md","encoding":"utf8","bytesWritten":4,"sha256":"\#(sha)"}}"#.utf8
        )
    }

    @Test func saveOverDeviceUsesTheConflictSheetHash() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")
        let http = TestHTTPTransport()
        http.respond = { call in
            if call.path.hasSuffix("/fs/write") {
                return self.writeResponse(sha: "new")
            }
            return self.emptyWalkResponse()
        }
        model.updateClient(editingClient(http))

        let outcome = await model.saveOverDevice(
            path: "A.md",
            content: "mine",
            baseHash: "sheet-sha"
        )
        guard case .saved = outcome else {
            Issue.record("expected .saved, got \(outcome)")
            return
        }
        let write = http.calls.last { $0.path.hasSuffix("/fs/write") }
        #expect(write?.body?["ifMatch"]?.stringValue == "sheet-sha")
    }

    @Test func saveOutcomeReturnsTheDeviceCopyOnStale() async {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let model = makeModel(defaults: store, vaults: [vault("v1", "One")], current: "v1")
        let http = TestHTTPTransport()
        http.respond = { call in
            if call.path.hasSuffix("/fs/write") {
                throw HTTPError.server(
                    statusCode: 412,
                    message: "file changed on disk",
                    detail: .object(["code": .string("stale")])
                )
            }
            if call.path.hasSuffix("/fs/readText") {
                return Data(
                    #"{"path":"/v/A.md","name":"A.md","size":6,"sha256":"device-sha","encoding":"utf8","content":"device","truncated":false,"binary":false,"serverTime":""}"#.utf8
                )
            }
            return self.emptyWalkResponse()
        }
        model.updateClient(editingClient(http))

        let outcome = await model.saveOutcome(
            path: "A.md",
            content: "mine",
            baseHash: "old"
        )
        guard case let .stale(device) = outcome else {
            Issue.record("expected .stale, got \(outcome)")
            return
        }
        #expect(device?.sha256 == "device-sha")
        #expect(device?.content == "device")
    }
}
