import Foundation
import Testing
@testable import ClientCore

@Suite struct WorkspaceFolderPathTests {
    private func entry(_ path: String, type: String = "directory") -> V2WorkspaceEntry {
        V2WorkspaceEntry(
            name: (path as NSString).lastPathComponent,
            path: path,
            type: type,
            size: nil,
            modifiedAt: nil
        )
    }

    @Test func visibleDirectoriesKeepFoldersOnlyAndSkipDotfiles() {
        let entries = [
            entry("/vault/Beta"),
            entry("/vault/.git"),
            entry("/vault/readme.md", type: "file"),
            entry("/vault/Alpha"),
            entry("/vault/.obsidian"),
            entry("/vault/Gamma"),
        ]

        #expect(WorkspaceFolderPath.visibleDirectories(entries).map(\.name) == ["Alpha", "Beta", "Gamma"])
    }

    @Test func equalNamesFallBackToPathOrder() {
        let entries = [entry("/b/Same"), entry("/a/Same")]

        #expect(WorkspaceFolderPath.visibleDirectories(entries).map(\.path) == ["/a/Same", "/b/Same"])
    }

    @Test func blankBrowsingPathsFallBackToTheDefaultVault() {
        #expect(WorkspaceFolderPath.browseRoot("   ") == "~/AgentsAnywhere/wiki")
        #expect(WorkspaceFolderPath.browseRoot(" /srv/wiki ") == "/srv/wiki")
    }

    @Test func deviceSpecificPathsCoverPosixAndWindowsForms() {
        #expect(WorkspaceFolderPath.isDeviceSpecificPath("/home/me/wiki"))
        #expect(WorkspaceFolderPath.isDeviceSpecificPath("C:\\Users\\me"))
        #expect(WorkspaceFolderPath.isDeviceSpecificPath("\\\\build\\share\\wiki"))
        #expect(WorkspaceFolderPath.isDeviceSpecificPath("C:"))
        #expect(WorkspaceFolderPath.isDeviceSpecificPath("d:relative"))
        #expect(!WorkspaceFolderPath.isDeviceSpecificPath("~/AgentsAnywhere/wiki"))
        #expect(!WorkspaceFolderPath.isDeviceSpecificPath("wiki"))
        #expect(!WorkspaceFolderPath.isDeviceSpecificPath(""))
    }

    @Test func homeRelativePathsShortenOnlyPathsUnderHome() {
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/home/ubuntu/AgentsAnywhere/wiki", home: "/home/ubuntu", windows: false
        ) == "~/AgentsAnywhere/wiki")
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/home/ubuntu", home: "/home/ubuntu/", windows: false
        ) == "~")
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/home/ubuntu2/wiki", home: "/home/ubuntu", windows: false
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/srv/wiki", home: "/home/ubuntu", windows: false
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/home/ubuntu/wiki", home: nil, windows: false
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "/wiki", home: "/", windows: false
        ) == nil)
    }

    @Test func homeRelativePathsHandleWindowsCasingAndSeparators() {
        #expect(WorkspaceFolderPath.homeRelativePath(
            "C:\\Users\\Me\\AgentsAnywhere\\wiki", home: "C:\\Users\\Me", windows: true
        ) == "~/AgentsAnywhere/wiki")
        #expect(WorkspaceFolderPath.homeRelativePath(
            "c:\\users\\me\\wiki", home: "C:\\Users\\Me", windows: true
        ) == "~/wiki")
        #expect(WorkspaceFolderPath.homeRelativePath(
            "C:\\Users\\MeX\\wiki", home: "C:\\Users\\Me", windows: true
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "\\\\build\\share\\home\\me\\docs", home: "\\\\build\\share\\home\\me", windows: true
        ) == "~/docs")
    }

    @Test func rootLikeHomesAreNotRewritten() {
        #expect(WorkspaceFolderPath.homeRelativePath(
            "C:\\Users\\me\\wiki", home: "C:\\", windows: true
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "C:/Users/me/wiki", home: "C:", windows: true
        ) == nil)
        #expect(WorkspaceFolderPath.homeRelativePath(
            "\\\\build\\share\\docs", home: "\\\\build\\share", windows: true
        ) == nil)
    }

    @Test func breadcrumbsWalkAPosixPathFromItsRoot() {
        let crumbs = WorkspaceFolderPath.breadcrumbs(for: "/home/ubuntu/wiki")

        #expect(crumbs.map(\.title) == ["/", "home", "ubuntu", "wiki"])
        #expect(crumbs.map(\.path) == ["/", "/home", "/home/ubuntu", "/home/ubuntu/wiki"])
    }

    @Test func breadcrumbsKeepADriveRootAndUseForwardSlashes() {
        let crumbs = WorkspaceFolderPath.breadcrumbs(for: "C:\\Users\\Me\\wiki")

        #expect(crumbs.map(\.title) == ["C:", "Users", "Me", "wiki"])
        #expect(crumbs.map(\.path) == ["C:/", "C:/Users", "C:/Users/Me", "C:/Users/Me/wiki"])
    }

    @Test func breadcrumbsAnchorAnUncShare() {
        let crumbs = WorkspaceFolderPath.breadcrumbs(for: "\\\\build\\share\\docs")

        #expect(crumbs.map(\.title) == ["\\\\build\\share", "docs"])
        #expect(crumbs.map(\.path) == ["//build/share", "//build/share/docs"])
    }

    @Test func nonAbsolutePathsStayOneSegment() {
        #expect(WorkspaceFolderPath.breadcrumbs(for: "~").map(\.path) == ["~"])
        #expect(WorkspaceFolderPath.breadcrumbs(for: "   ").isEmpty)
    }

    @Test func appendingJoinsPosixAndWindowsDirectories() {
        #expect(WorkspaceFolderPath.appending("wiki", to: "/") == "/wiki")
        #expect(WorkspaceFolderPath.appending("wiki", to: "/home/me") == "/home/me/wiki")
        #expect(WorkspaceFolderPath.appending("wiki", to: "C:\\") == "C:/wiki")
        #expect(WorkspaceFolderPath.appending("wiki", to: "C:\\Users\\me") == "C:/Users/me/wiki")
        #expect(WorkspaceFolderPath.appending("wiki", to: "\\\\build\\share\\") == "//build/share/wiki")
        #expect(WorkspaceFolderPath.appending("wiki", to: "") == nil)
    }

    @Test func posixNamesRejectSeparatorsAndDotEntries() {
        #expect(WorkspaceFolderPath.folderNameProblem("", windows: false) == .empty)
        #expect(WorkspaceFolderPath.folderNameProblem("   ", windows: false) == .empty)
        #expect(WorkspaceFolderPath.folderNameProblem(".", windows: false) == .dotEntry)
        #expect(WorkspaceFolderPath.folderNameProblem("..", windows: false) == .dotEntry)
        #expect(WorkspaceFolderPath.folderNameProblem("a/b", windows: false) == .invalidCharacters)
        #expect(WorkspaceFolderPath.folderNameProblem("back\\slash", windows: false) == nil)
        #expect(WorkspaceFolderPath.folderNameProblem("notes", windows: false) == nil)
        #expect(WorkspaceFolderPath.folderNameProblem(String(repeating: "a", count: 256), windows: false) == .tooLong)
    }

    @Test func windowsNamesRejectReservedAndSpecialCharacters() {
        #expect(WorkspaceFolderPath.folderNameProblem("CON", windows: true) == .windowsReserved)
        #expect(WorkspaceFolderPath.folderNameProblem("com1.txt", windows: true) == .windowsReserved)
        #expect(WorkspaceFolderPath.folderNameProblem("a:b", windows: true) == .invalidCharacters)
        #expect(WorkspaceFolderPath.folderNameProblem("a\\b", windows: true) == .invalidCharacters)
        #expect(WorkspaceFolderPath.folderNameProblem("notes.", windows: true) == .invalidCharacters)
        #expect(WorkspaceFolderPath.folderNameProblem("console", windows: true) == nil)
        #expect(WorkspaceFolderPath.isValidFolderName("notes", windows: true))
        #expect(!WorkspaceFolderPath.isValidFolderName("NUL", windows: true))
    }
}

@Suite @MainActor struct WorkspaceFolderBrowserModelTests {
    private func service(_ http: TestHTTPTransport) -> V2WorkspaceFilesService {
        .init(connectorAPI: V2ConnectorAPI(transport: http), serverURL: URL(string: "https://example.test")!)
    }

    private func directory(
        _ path: String,
        type: String = "directory",
        target: String? = nil,
        entries: [[String: Any]] = []
    ) throws -> Data {
        var result: [String: Any] = ["path": path, "targetType": type, "entries": entries]
        if let target { result["targetPath"] = target }
        return try JSONSerialization.data(withJSONObject: ["ok": true, "result": result])
    }

    private func entry(_ name: String, type: String) -> [String: Any] {
        ["name": name, "path": "/vault/" + name, "type": type]
    }

    @Test func loadKeepsFoldersOnlyAndRemembersTheResolvedPath() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in
            try self.directory("/vault", entries: [
                self.entry("Notes", type: "directory"),
                self.entry(".git", type: "directory"),
                self.entry("readme.md", type: "file"),
            ])
        }
        let model = WorkspaceFolderBrowserModel()

        await model.load(connectorId: "device", root: "~", path: ".", service: service(http))

        #expect(model.resolvedPath == "/vault")
        #expect(model.directories.map(\.name) == ["Notes"])
        #expect(model.selectablePath == "/vault")
        #expect(model.errorMessage == nil && !model.isLoading)
        #expect(http.calls.first?.body?["root"] == .string("~"))
        #expect(http.calls.first?.body?["path"] == .string("."))
    }

    @Test func loadHomeResolvesTheDeviceHomeWithoutTouchingTheListing() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in try self.directory("/home/me", entries: []) }
        let model = WorkspaceFolderBrowserModel()

        await model.loadHome(connectorId: "device", service: service(http))

        #expect(model.remoteHome == "/home/me")
        #expect(model.directories.isEmpty)
        #expect(http.calls.first?.body?["root"] == .string("~"))
        #expect(http.calls.first?.body?["path"] == .string("."))
    }

    @Test func failedHomeResolutionLeavesAbsolutePathsInPlace() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in throw URLError(.timedOut) }
        let model = WorkspaceFolderBrowserModel()

        await model.loadHome(connectorId: "device", service: service(http))

        #expect(model.remoteHome == nil)
    }

    @Test func homeResolutionIgnoresNonDirectoryTargets() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in
            try self.directory("/existing-parent", type: "missing", target: "/home/me")
        }
        let model = WorkspaceFolderBrowserModel()

        await model.loadHome(connectorId: "device", service: service(http))

        #expect(model.remoteHome == nil, "fs/list answers the nearest ancestor for a missing home")
    }

    @Test func missingTargetIsNotSelectable() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in try self.directory("/home/me", type: "missing", target: "/home/me/wiki") }
        let model = WorkspaceFolderBrowserModel()

        await model.load(connectorId: "device", root: "~/AgentsAnywhere/wiki", path: ".", service: service(http))

        #expect(model.missingTarget == "/home/me/wiki")
        #expect(model.selectablePath == nil)
        #expect(!model.canCreateFolder)
    }

    @Test func fileTargetNeverConfirmsTheParent() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in try self.directory("/vault", type: "file", target: "/vault/readme.md") }
        let model = WorkspaceFolderBrowserModel()

        await model.load(connectorId: "device", root: "~", path: "readme.md", service: service(http))

        #expect(model.selectablePath == nil)
        #expect(model.missingTarget == nil)
        #expect(!model.canCreateFolder)
    }

    @Test func permissionFailuresAreClassified() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in
            throw HTTPError.server(statusCode: 502, message: "PermissionError: [Errno 13] Permission denied: '/root'")
        }
        let model = WorkspaceFolderBrowserModel()

        await model.load(connectorId: "device", root: "~", path: "/root", service: service(http))

        #expect(model.errorKind == .permission)
        #expect(model.errorMessage != nil)
        #expect(model.selectablePath == nil)
    }

    @Test func offlineConnectorsAreClassified() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in throw HTTPError.server(statusCode: 409, message: "connector is offline") }
        let model = WorkspaceFolderBrowserModel()

        await model.load(connectorId: "device", root: "~", path: "/srv", service: service(http))

        #expect(model.errorKind == .offline)
        #expect(model.errorMessage != nil)
    }

    @Test func failedNavigationRevokesConfirmationButKeepsTheListing() async throws {
        let http = TestHTTPTransport()
        http.respond = { _ in
            try self.directory("/vault", entries: [self.entry("Notes", type: "directory")])
        }
        let model = WorkspaceFolderBrowserModel()
        await model.load(connectorId: "device", root: "~", path: "/vault", service: service(http))
        #expect(model.selectablePath == "/vault")

        http.respond = { _ in throw URLError(.timedOut) }
        await model.load(connectorId: "device", root: "~", path: "/vault/denied", service: service(http))

        #expect(model.selectablePath == nil)
        #expect(model.errorMessage != nil)
        #expect(model.resolvedPath == "/vault")
        #expect(model.directories.map(\.name) == ["Notes"])
    }

    @Test func slowerOlderResponseDoesNotReplaceANewerListing() async throws {
        let http = TestHTTPTransport(), gate = TestGate(), model = WorkspaceFolderBrowserModel()
        http.respond = { call in
            let path = try #require(call.body?["path"]?.stringValue)
            if path == "/first" { await gate.wait() }
            return try self.directory(path, entries: [
                ["name": (path as NSString).lastPathComponent, "path": path, "type": "directory"],
            ])
        }
        let first = Task {
            await model.load(connectorId: "device", root: "~", path: "/first", service: service(http))
        }
        defer { gate.release() }
        try await eventually { http.calls.count == 1 }
        #expect(model.isLoading && model.selectablePath == nil)

        await model.load(connectorId: "device", root: "~", path: "/second", service: service(http))
        #expect(model.selectablePath == "/second" && !model.isLoading)

        gate.release()
        await first.value
        #expect(model.resolvedPath == "/second")
        #expect(model.directories.map(\.name) == ["second"])
    }
}
