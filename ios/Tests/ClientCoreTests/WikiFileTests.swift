import Foundation
import Testing
@testable import ClientCore

// MARK: - Kinds

@Suite struct WikiFileKindTests {
    @Test func classifiesByExtensionCaseInsensitively() {
        #expect(WikiFileKind(name: "Note.MD") == .markdown)
        #expect(WikiFileKind(name: "Photo.JPG") == .image)
        #expect(WikiFileKind(name: "scan.pdf") == .pdf)
        #expect(WikiFileKind(name: "notes.TXT") == .text)
        #expect(WikiFileKind(name: "song.flac") == .audio)
        #expect(WikiFileKind(name: "clip.MOV") == .video)
        #expect(WikiFileKind(name: "bundle.zip") == .archive)
        #expect(WikiFileKind(name: "blob") == .other)
        #expect(WikiFileKind(name: "archive.tar.gz") == .archive)
    }

    @Test func dotfilesHaveNoExtension() {
        let parts = WikiPathName.splitExtension(".env")
        #expect(parts.base == ".env")
        #expect(parts.extension == "")
    }
}

// MARK: - Path names

@Suite struct WikiPathNameTests {
    @Test func availableNameAddsACounterBeforeTheExtension() {
        #expect(WikiPathName.availableName("photo.png", occupied: []) == "photo.png")
        #expect(WikiPathName.availableName("photo.png", occupied: ["photo.png"]) == "photo 2.png")
        #expect(
            WikiPathName.availableName(
                "photo.png",
                occupied: ["photo.png", "photo 2.png"]
            ) == "photo 3.png"
        )
        #expect(WikiPathName.availableName("notes", occupied: ["notes"]) == "notes 2")
        #expect(WikiPathName.availableName(".env", occupied: [".env"]) == ".env 2")
    }

    @Test func collisionsCompareCaseInsensitively() {
        #expect(WikiPathName.availableName("A.md", occupied: ["a.md"]) == "A 2.md")
    }

    @Test func occupiedNamesIncludeChildrenOfDeepPaths() {
        let existing: Set<String> = ["notes/deep/A.md", "top.png"]
        #expect(
            WikiPathName.occupiedNames(in: "notes", existing: existing) == ["deep"]
        )
        #expect(WikiPathName.occupiedNames(in: "", existing: existing) == ["notes", "top.png"])
    }

    @Test func availablePathKeepsTheFolder() {
        let existing: Set<String> = ["notes/A.md"]
        #expect(WikiPathName.availablePath("notes/A.md", existing: existing) == "notes/A 2.md")
        #expect(WikiPathName.availablePath("notes/B.md", existing: existing) == "notes/B.md")
    }

    @Test func isOccupiedCountsChildrenOfADirectory() {
        let existing: Set<String> = ["notes/deep/A.md"]
        #expect(WikiPathName.isOccupied("notes", existing: existing))
        #expect(WikiPathName.isOccupied("notes/deep", existing: existing))
        #expect(!WikiPathName.isOccupied("notes/other", existing: existing))
    }

    @Test func parentAndLastComponentUseForwardSlashes() {
        #expect(WikiPathName.parent(of: "notes/deep/A.md") == "notes/deep")
        #expect(WikiPathName.parent(of: "A.md") == "")
        #expect(WikiPathName.lastComponent(of: "notes/A.md") == "A.md")
        #expect(WikiPathName.joined("", "A.md") == "A.md")
        #expect(WikiPathName.joined("notes", "A.md") == "notes/A.md")
    }

    @Test func editorSafeNamesReplaceWikilinkDelimiters() {
        #expect(WikiPathName.editorSafeName("photo.png") == "photo.png")
        #expect(WikiPathName.editorSafeName("a#b.jpg") == "a-b.jpg")
        #expect(WikiPathName.editorSafeName("a|b[c].png") == "a-b-c-.png")
        #expect(WikiPathName.editorSafeName(" 图 #1.png ") == "图 -1.png")
    }

    @Test func uploadNamesRejectPathSeparatorsAndTraversal() {
        #expect(WikiPathName.isValidFileName("photo.png"))
        #expect(WikiPathName.isValidFileName(".hidden"))
        #expect(!WikiPathName.isValidFileName("a/b.png"))
        #expect(!WikiPathName.isValidFileName("a\\b.png"))
        #expect(!WikiPathName.isValidFileName(".."))
        #expect(!WikiPathName.isValidFileName("."))
        #expect(!WikiPathName.isValidFileName("a:b.png"))
        #expect(!WikiPathName.isValidFileName("name."))
        #expect(!WikiPathName.isValidFileName("   "))
        #expect(!WikiPathName.isValidFileName(".aa-trash.json"))
    }

    @Test func validateRejectsTheTrashManifestName() {
        #expect(
            WikiPathName.validate(".aa-trash.json", folder: "", existing: [])
                == .reserved
        )
    }

    @Test func validationFlagsEmptyIllegalAndDuplicateNames() {
        #expect(WikiPathName.validate("  ", folder: "", existing: []) == .empty)
        #expect(WikiPathName.validate("a/b", folder: "", existing: []) == .invalidCharacters)
        #expect(WikiPathName.validate("a:b", folder: "", existing: []) == .invalidCharacters)
        #expect(WikiPathName.validate("..", folder: "", existing: []) == .reserved)
        #expect(WikiPathName.validate(".hidden", folder: "", existing: []) == .reserved)
        #expect(WikiPathName.validate("note", folder: "", existing: ["note"]) == .duplicate)
        #expect(
            WikiPathName.validate(
                "note",
                folder: "",
                existing: ["note"],
                ignoring: "note"
            ) == nil
        )
        #expect(WikiPathName.validate("fresh", folder: "notes", existing: ["notes/fresh"]) == .duplicate)
        #expect(WikiPathName.validate("fresh", folder: "notes", existing: ["other/fresh"]) == nil)
    }
}

// MARK: - Trash parsing

@Suite struct WikiTrashParserTests {
    private func file(_ relative: String, size: Int = 10) -> V2WorkspaceWalkFile {
        V2WorkspaceWalkFile(
            path: "/vault/.trash/" + relative,
            relativePath: relative,
            name: (relative as NSString).lastPathComponent,
            size: size,
            modifiedMs: 0,
            links: nil
        )
    }

    private func dir(_ relative: String) -> V2WorkspaceWalkDir {
        V2WorkspaceWalkDir(path: "/vault/.trash/" + relative, relativePath: relative)
    }

    @Test func parsesBatchEntriesAndKeepsTheOriginalRelativePath() throws {
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("20261130-081500/notes/A.md", size: 11),
                file("20261130-081500/B.png", size: 22),
            ],
            truncated: false,
            dirs: [dir("20261130-081500"), dir("20261130-081500/notes")]
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        #expect(snapshot.entries.count == 2)
        let a = try #require(snapshot.entries.first { $0.name == "A.md" })
        #expect(a.originalPath == "notes/A.md")
        #expect(a.trashedPath == ".trash/20261130-081500/notes/A.md")
        #expect(a.batch == "20261130-081500")
        #expect(a.kind == .file)
        #expect(a.size == 11)
        #expect(!a.isLegacy)
        #expect(a.restorePath == "notes/A.md")
        #expect(a.deletedAt != nil)
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.groups.first?.batch == "20261130-081500")
    }

    @Test func legacyRootEntriesHaveNoOriginalPath() throws {
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [file("20261130-081500-2-Old.md", size: 5)],
            truncated: false,
            dirs: []
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        let entry = try #require(snapshot.entries.first)
        #expect(entry.isLegacy)
        #expect(entry.originalPath == nil)
        #expect(entry.batch == nil)
        #expect(entry.name == "Old.md")
        #expect(entry.restorePath == "Old.md")
        #expect(entry.deletedAt != nil)
        #expect(snapshot.groups.first?.isLegacy == true)
        #expect(snapshot.groups.first?.id == "legacy")
    }

    @Test func emptyDirectoriesBecomeDirectoryEntries() throws {
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [],
            truncated: false,
            dirs: [
                dir("20261130-090000"),
                dir("20261130-090000/旧文件夹"),
                dir("20261130-090000/旧文件夹/更深"),
            ]
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        let entry = try #require(snapshot.entries.first)
        #expect(entry.kind == .directory)
        #expect(entry.originalPath == "旧文件夹")
        #expect(entry.name == "旧文件夹")
        #expect(entry.trashedPath == ".trash/20261130-090000/旧文件夹")
        #expect(snapshot.entries.count == 1)
    }

    @Test func manifestListsADeletedDirectoryAsOneEntry() throws {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("\(batch)/.aa-trash.json"),
                file("\(batch)/notes/A.md", size: 11),
                file("\(batch)/B.png", size: 22),
            ],
            truncated: false,
            dirs: [dir(batch), dir("\(batch)/notes")]
        )

        let snapshot = WikiTrashParser.snapshot(
            from: result,
            manifests: [batch: ["notes", "B.png"]]
        )

        #expect(snapshot.entries.count == 2)
        #expect(!snapshot.entries.contains { $0.trashedPath.hasSuffix(".aa-trash.json") })
        let folder = try #require(snapshot.entries.first { $0.name == "notes" })
        #expect(folder.kind == .directory)
        #expect(folder.originalPath == "notes")
        #expect(folder.trashedPath == ".trash/\(batch)/notes")
        #expect(folder.size == 11)
        #expect(folder.batch == batch)
        let image = try #require(snapshot.entries.first { $0.name == "B.png" })
        #expect(image.kind == .file)
        #expect(image.originalPath == "B.png")
        #expect(image.size == 22)
    }

    @Test func manifestWithoutUsableRootsFallsBackToLeafEntries() {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("\(batch)/.aa-trash.json"),
                file("\(batch)/notes/A.md"),
            ],
            truncated: false,
            dirs: [dir(batch), dir("\(batch)/notes")]
        )

        let snapshot = WikiTrashParser.snapshot(from: result, manifests: [batch: []])

        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries.first?.originalPath == "notes/A.md")
        #expect(snapshot.entries.first?.kind == .file)
        #expect(!snapshot.entries.contains { $0.trashedPath.hasSuffix(".aa-trash.json") })
    }

    @Test func manifestAncestorsAreNotListedAfterARestore() {
        let batch = "20261130-081500"
        // Shape after restoring notes/A.md: the batch keeps only its manifest,
        // but the connector-created parent `notes` scaffold is still on disk.
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [file("\(batch)/.aa-trash.json")],
            truncated: false,
            dirs: [dir(batch), dir("\(batch)/notes")]
        )

        let snapshot = WikiTrashParser.snapshot(
            from: result,
            manifests: [batch: ["notes/A.md"]]
        )

        #expect(snapshot.entries.isEmpty)
        #expect(snapshot.groups.isEmpty)
    }

    @Test func emptyBatchSweepOnlyTargetsManifestOnlyBatches() {
        let manifestOnly = "20261130-081500"
        let withFile = "20261130-081501"
        let withSidecar = "20261130-081502"
        let withDirectory = "20261130-081503"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("\(manifestOnly)/.aa-trash.json"),
                file("\(withFile)/.aa-trash.json"),
                file("\(withFile)/A.md"),
                file("\(withSidecar)/.aa-trash.json"),
                file("\(withSidecar)/.aa-upload-1234"),
                file("\(withDirectory)/.aa-trash.json"),
            ],
            truncated: false,
            dirs: [
                dir(manifestOnly),
                dir(withFile),
                dir(withSidecar),
                dir(withDirectory),
                dir("\(withDirectory)/keep"),
            ]
        )

        #expect(
            WikiTrashParser.emptyBatchNames(from: result)
                == [manifestOnly, withSidecar]
        )
    }

    @Test func emptyBatchSweepNeverRunsOnATruncatedWalk() {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [file("\(batch)/.aa-trash.json")],
            truncated: true,
            dirs: [dir(batch)]
        )

        #expect(WikiTrashParser.emptyBatchNames(from: result).isEmpty)
    }

    @Test func manifestDirectorySurvivesAMissingDirsList() {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("\(batch)/.aa-trash.json"),
                file("\(batch)/notes/A.md", size: 10),
            ],
            truncated: false,
            dirs: []
        )

        let snapshot = WikiTrashParser.snapshot(
            from: result,
            manifests: [batch: ["notes"]]
        )

        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries.first?.kind == .directory)
        #expect(snapshot.entries.first?.originalPath == "notes")
        #expect(snapshot.entries.first?.size == 10)
    }

    @Test func unknownTopLevelTrashDirectoriesStayVisible() {
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [file("manual/x.md", size: 7)],
            truncated: false,
            dirs: [dir("manual")]
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries.first?.name == "x.md")
        #expect(snapshot.entries.first?.originalPath == nil)
        #expect(snapshot.entries.first?.isLegacy == true)
        #expect(snapshot.entries.first?.size == 7)
    }

    @Test func manifestRootsThatNoLongerExistAreSkipped() {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [file("\(batch)/.aa-trash.json")],
            truncated: false,
            dirs: [dir(batch)]
        )

        let snapshot = WikiTrashParser.snapshot(
            from: result,
            manifests: [batch: ["ghost-folder"]]
        )

        #expect(snapshot.entries.isEmpty)
    }

    @Test func decodeManifestSanitizesAndDedupesRoots() {
        let content = #"{"version":1,"roots":["notes","notes","../escape","/abs","~/home","a\\b","./c"]}"#
        #expect(WikiTrashParser.decodeManifest(content) == ["notes", "a/b", "c"])
        #expect(WikiTrashParser.decodeManifest("not json") == nil)
        #expect(WikiTrashParser.decodeManifest(#"{"version":1,"roots":[]}"#) == nil)
    }

    @Test func uploadSidecarsNeverAppearInTheListing() {
        let batch = "20261130-081500"
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("\(batch)/.aa-upload-1234"),
                file("\(batch)/A.md"),
            ],
            truncated: false,
            dirs: [dir(batch)]
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        #expect(snapshot.entries.map(\.name) == ["A.md"])
    }

    @Test func groupsSortNewestFirstAndLegacyLast() {
        let result = V2WorkspaceWalkResult(
            path: "/vault/.trash",
            files: [
                file("20261130-081500/A.md"),
                file("20261201-090000/B.md"),
                file("20260101-000000-Legacy.md"),
            ],
            truncated: false,
            dirs: [
                dir("20261130-081500"),
                dir("20261201-090000"),
            ]
        )

        let snapshot = WikiTrashParser.snapshot(from: result)

        #expect(snapshot.groups.map(\.id) == ["20261201-090000", "20261130-081500", "legacy"])
    }

    @Test func batchDateParsesTheStampPrefixOnly() throws {
        let date = try #require(WikiTrashParser.batchDate("20261130-081500-2"))
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        #expect(components.year == 2026)
        #expect(components.month == 11)
        #expect(components.day == 30)
        #expect(components.hour == 8)
        #expect(components.minute == 15)
        #expect(components.second == 0)
        #expect(WikiTrashParser.batchDate("2026-11-30") == nil)
        #expect(WikiTrashParser.batchDate("not-a-stamp") == nil)
    }

    @Test func legacyRemainderStripsStampAndOldCounter() {
        let first = WikiTrashParser.legacyRemainder("20261130-081500-Note.md")
        #expect(first.name == "Note.md")
        #expect(first.date != nil)

        let second = WikiTrashParser.legacyRemainder("20261130-081500-2-Photo.png")
        #expect(second.name == "Photo.png")

        let plain = WikiTrashParser.legacyRemainder("unrelated.md")
        #expect(plain.name == "unrelated.md")
        #expect(plain.date == nil)
    }
}

// MARK: - Upload planning

@Suite struct WikiUploadPlanTests {
    @Test func emptyFilesStillSendOneFinalBlock() {
        #expect(WikiUploadPlan.chunks(size: 0) == [0..<0])
    }

    @Test func chunksUse256KiBBlocks() {
        let size = WikiUploadLimits.chunkSize
        #expect(WikiUploadPlan.chunks(size: size) == [0..<size])
        #expect(WikiUploadPlan.chunks(size: size + 1) == [0..<size, size..<(size + 1)])
        #expect(WikiUploadPlan.chunks(size: size * 2) == [0..<size, size..<(size * 2)])
    }

    @Test func sizeLimitIs100MB() {
        #expect(WikiUploadPlan.isValid(size: 0))
        #expect(WikiUploadPlan.isValid(size: WikiUploadLimits.maxFileSize))
        #expect(!WikiUploadPlan.isValid(size: WikiUploadLimits.maxFileSize + 1))
        #expect(!WikiUploadPlan.isValid(size: -1))
    }
}

// MARK: - Error mapping

@Suite struct WikiFileErrorMappingTests {
    @Test func detectsAlreadyExistsFromServerMessages() {
        let error = HTTPError.server(
            statusCode: 502,
            message: "destination already exists: /vault/notes/A.md",
            detail: nil
        )
        #expect(WikiFileErrorMapping.isAlreadyExists(error))
        #expect(WikiFileErrorMapping.message(for: error) == "同名项目已存在。")
    }

    @Test func detectsAlreadyExistsFromRuntimeCodes() {
        let error = V2RuntimeError(code: "FileExistsError", message: "boom")
        #expect(WikiFileErrorMapping.isAlreadyExists(error))
    }

    @Test func detectsTheAppsOwnNameConflictError() {
        let error = WikiFileError.nameConflict(path: "notes/photo.png")
        #expect(WikiFileErrorMapping.isAlreadyExists(error))
        // The test bundle has no string catalog, so this is the zh-Hans key.
        #expect(WikiFileErrorMapping.message(for: error) == "同名项目已存在。")
    }

    @Test func offlineAndCancelledHavePlainCopy() {
        let offline = V2ClientFailure(kind: .offline, message: "offline")
        #expect(WikiFileErrorMapping.message(for: offline) == "网络不可用，请检查连接后重试。")
        let cancelled = V2ClientFailure(kind: .cancelled, message: "cancelled")
        #expect(WikiFileErrorMapping.message(for: cancelled) == "操作已取消。")
    }

    @Test func unrelatedServerMessagesPassThrough() {
        let error = HTTPError.server(statusCode: 500, message: "disk full", detail: nil)
        #expect(!WikiFileErrorMapping.isAlreadyExists(error))
        #expect(WikiFileErrorMapping.message(for: error) == "disk full")
    }

    @Test func unsupportedConnectorMethodsAskForAnUpdate() {
        let error = HTTPError.server(
            statusCode: 502,
            message: "unsupported local method: fs.upload",
            detail: nil
        )
        #expect(
            WikiFileErrorMapping.message(for: error)
                == "请更新设备上的 Connector 后重试。"
        )
    }

    @Test func detectsStaleFromAPreconditionFailure() {
        let error = HTTPError.server(
            statusCode: 412,
            message: "precondition failed",
            detail: nil
        )
        #expect(WikiFileErrorMapping.isStale(error))
    }

    @Test func detectsStaleFromTheServerDetailCode() {
        let error = HTTPError.server(
            statusCode: 502,
            message: "写入被拒绝",
            detail: .object([
                "code": .string("stale"),
                "message": .string("expected sha256=a, found sha256=b"),
            ])
        )
        #expect(WikiFileErrorMapping.isStale(error))
    }

    @Test func detectsStaleFromRuntimeAndClientCodes() {
        #expect(
            WikiFileErrorMapping.isStale(
                V2RuntimeError(code: "stale", message: "mismatch")
            )
        )
        #expect(
            WikiFileErrorMapping.isStale(
                V2ClientFailure(kind: .rejected, message: "mismatch", code: "stale")
            )
        )
        #expect(
            !WikiFileErrorMapping.isStale(
                V2RuntimeError(code: "OtherError", message: "boom")
            )
        )
        #expect(!WikiFileErrorMapping.isStale(V2ClientFailure(kind: .rejected, message: "boom")))
    }

    @Test func detectsStaleFromTheOldServerMessages() {
        for message in [
            "file changed on disk (expected sha256=abc, found sha256=def)",
            "file already exists (create-only write)",
            "file disappeared (expected sha256=abc)",
        ] {
            let error = HTTPError.server(statusCode: 502, message: message, detail: nil)
            #expect(WikiFileErrorMapping.isStale(error))
        }
    }

    @Test func ordinaryFailuresAreNotStale() {
        #expect(
            !WikiFileErrorMapping.isStale(
                HTTPError.server(statusCode: 502, message: "connector timeout", detail: nil)
            )
        )
        #expect(
            !WikiFileErrorMapping.isStale(
                HTTPError.server(statusCode: 500, message: "disk full", detail: nil)
            )
        )
        #expect(!WikiFileErrorMapping.isStale(V2ClientFailure(kind: .offline, message: "offline")))
        #expect(!WikiFileErrorMapping.isStale(CancellationError()))
        #expect(!WikiFileErrorMapping.isStale(WikiFileError.nameConflict(path: "a.png")))
    }
}

// MARK: - Write conflict mapping

@Suite @MainActor struct WikiClientSaveTests {
    private func client(_ http: TestHTTPTransport) -> WikiClient {
        WikiClient(
            files: V2WorkspaceFilesService(
                connectorAPI: V2ConnectorAPI(transport: http),
                serverURL: URL(string: "https://example.test")!
            ),
            realtime: nil
        )
    }

    private func vault() -> WikiVault {
        WikiVault(
            id: "v1",
            name: "One",
            connectorId: "c1",
            root: "~/Wiki/One",
            template: WikiTemplate.notes.rawValue,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    @Test func aStaleWriteSurfacesAsWikiEditError() async {
        let http = TestHTTPTransport()
        http.respond = { _ in
            throw HTTPError.server(
                statusCode: 412,
                message: "file changed on disk (expected sha256=old, found sha256=new)",
                detail: .object([
                    "code": .string("stale"),
                    "message": .string("file changed on disk (expected sha256=old, found sha256=new)"),
                ])
            )
        }

        do {
            _ = try await client(http).save(
                vault(),
                path: "A.md",
                content: "mine",
                baseHash: "old"
            )
            Issue.record("expected WikiEditError.stale")
        } catch let error as WikiEditError {
            #expect(error == .stale)
        } catch {
            Issue.record("expected WikiEditError.stale, got another error")
        }
    }

    @Test func otherServerFailuresPassThroughUntouched() async {
        let http = TestHTTPTransport()
        http.respond = { _ in
            throw HTTPError.server(statusCode: 502, message: "connector timeout", detail: nil)
        }

        do {
            _ = try await client(http).save(
                vault(),
                path: "A.md",
                content: "mine",
                baseHash: "old"
            )
            Issue.record("expected the server error to pass through")
        } catch let error as HTTPError {
            #expect(error.statusCode == 502)
        } catch {
            Issue.record("expected the HTTPError to pass through")
        }
    }
}
