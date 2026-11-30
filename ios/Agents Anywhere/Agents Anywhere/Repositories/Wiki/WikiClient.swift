import Foundation

/// Thin Wiki layer over the connector workspace-file API.
///
/// The connector owns the files; this type only maps wire values to the small
/// Wiki models. Writes are hash-guarded (`ifMatch`) so a note changed by the
/// agent between read and save comes back as a conflict instead of being
/// silently overwritten.
nonisolated struct WikiScanResult: Sendable {
    /// One metadata scan: the notes, the non-markdown attachments and
    /// folder-only paths (empty folders included, so an untouched 收件箱 still
    /// renders). Notes and attachments come from separate walks: a vault with
    /// many files must not push notes past the walk cap, and an attachment
    /// walk that filled the cap is reported instead of silently hiding files.
    let notes: [WikiNoteSummary]
    let attachments: [WikiAttachmentSummary]
    let directories: [String]
    let attachmentsTruncated: Bool
    /// The note walk hit its file ceiling, so `notes` is only part of the
    /// vault. The mirror must not treat the missing rows as deleted.
    let notesTruncated: Bool
}

nonisolated struct WikiClient {
    let files: V2WorkspaceFilesService
    /// Change hints for the open vault. Optional so previews and tests keep
    /// building a client with files alone; a missing feed only loses realtime
    /// freshness, never the wiki itself.
    var realtime: (any V2RealtimeAPIProtocol)? = nil

    // MARK: - Realtime

    /// Opens the vault's change feed after a single-use ticket. Returns nil
    /// when this client has no realtime transport (previews/tests).
    func updates(
        _ vault: WikiVault,
        clientID: String
    ) async throws -> AsyncThrowingStream<V2WikiChangeEvent, Error>? {
        guard let realtime else { return nil }
        let ticket = try await realtime.ticket(
            clientId: clientID,
            scope: .wiki(connectorId: vault.connectorId, root: vault.root)
        )
        return try realtime.wikiChanges(
            connectorId: vault.connectorId,
            root: vault.root,
            ticket: ticket.ticket
        )
    }

    // MARK: - Reads

    func scan(_ vault: WikiVault) async throws -> WikiScanResult {
        // Notes get their own md-only walk so the attachment listing can never
        // consume the note cap. The attachment walk is best effort: a failure
        // keeps the notes and reports truncation instead of blanking the vault.
        async let noteWalk = files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            extensions: ["md"],
            includeDirs: true
        )
        async let fileWalk = files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            extensions: nil,
            includeDirs: false
        )
        let noteResult = try await noteWalk
        let fileResult = try? await fileWalk
        return Self.scanResult(notes: noteResult, files: fileResult)
    }

    /// One directory-aware walk for the relationship graph: the raw files
    /// (each with its `[[links]]`) plus the folder-only paths. Only the graph
    /// pays for reading note bodies; `scan` stays the metadata-only read.
    func graph(_ vault: WikiVault) async throws -> WikiGraphData {
        let result = try await files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            extensions: ["md"],
            includeLinks: true,
            includeDirs: true
        )
        return Self.graphData(from: result)
    }

    // MARK: - Wire mapping (pure, unit-tested without a transport)

    static func scanResult(
        notes noteResult: V2WorkspaceWalkResult,
        files fileResult: V2WorkspaceWalkResult?
    ) -> WikiScanResult {
        let notes = noteResult.files
            .map { summary($0, relativePath: normalizedRelativePath($0.relativePath)) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        // Notes are authoritative: the md-only walk decides what is a note.
        // Everything else (including `.markdown/.mdown/.mkd` variants the note
        // filter does not match) stays visible as an attachment rather than
        // disappearing from both lists.
        let notePaths = Set(notes.map(\.path))
        var attachments: [WikiAttachmentSummary] = []
        for file in fileResult?.files ?? [] {
            let relative = normalizedRelativePath(file.relativePath)
            guard !notePaths.contains(relative) else { continue }
            attachments.append(
                WikiAttachmentSummary(
                    path: relative,
                    name: file.name,
                    size: file.size,
                    modified: Date(timeIntervalSince1970: Double(file.modifiedMs) / 1000)
                )
            )
        }
        attachments.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        let directories = (noteResult.dirs ?? []).map {
            $0.relativePath.replacingOccurrences(of: "\\", with: "/")
        }
        return WikiScanResult(
            notes: notes,
            attachments: attachments,
            directories: directories,
            // A failed attachment walk is just as partial as a capped one.
            attachmentsTruncated: fileResult == nil || fileResult?.truncated == true,
            notesTruncated: noteResult.truncated
        )
    }

    static func graphData(from result: V2WorkspaceWalkResult) -> WikiGraphData {
        let notes = result.files
            .map { summary($0, relativePath: normalizedRelativePath($0.relativePath)) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        var links: [String: [String]] = [:]
        for file in result.files {
            let relative = file.relativePath.replacingOccurrences(of: "\\", with: "/")
            links[relative] = file.links ?? []
        }
        let dirs = (result.dirs ?? []).map {
            $0.relativePath.replacingOccurrences(of: "\\", with: "/")
        }
        return WikiGraphBuilder.build(
            notes: notes,
            links: links,
            dirs: dirs,
            truncated: result.truncated
        )
    }

    private static func normalizedRelativePath(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
    }

    private static func summary(
        _ file: V2WorkspaceWalkFile,
        relativePath: String
    ) -> WikiNoteSummary {
        WikiNoteSummary(
            path: relativePath,
            title: title(for: relativePath),
            modified: Date(timeIntervalSince1970: Double(file.modifiedMs) / 1000),
            size: file.size
        )
    }

    func note(_ vault: WikiVault, path: String) async throws -> WikiNote {
        let response = try await files.readText(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path
        )
        // Editing a clipped or binary body would write the clipped text back.
        guard !response.truncated, !response.binary else {
            throw V2BusinessError.workspaceNoteTooLargeToEdit
        }
        return WikiNote(
            path: path,
            title: Self.title(for: path),
            content: response.content,
            sha256: response.sha256,
            modified: Date()
        )
    }

    // MARK: - Writes

    func save(
        _ vault: WikiVault,
        path: String,
        content: String,
        baseHash: String?
    ) async throws -> WikiNote {
        do {
            let result = try await files.writeText(
                connectorId: vault.connectorId,
                root: vault.root,
                path: path,
                content: content,
                ifMatch: baseHash
            )
            return WikiNote(
                path: path,
                title: Self.title(for: path),
                content: content,
                sha256: result.sha256,
                modified: Date()
            )
        } catch {
            // The editor branches on a typed conflict instead of parsing
            // messages; transport and other failures pass through untouched.
            if WikiFileErrorMapping.isStale(error) {
                throw WikiEditError.stale
            }
            throw error
        }
    }

    func create(
        _ vault: WikiVault,
        folder: String,
        title: String,
        existingPaths: Set<String>,
        content: String? = nil
    ) async throws -> WikiNoteSummary {
        let base = WikiLinkParser.fileName(from: title)
        let prefix = folder.isEmpty ? "" : folder + "/"
        var fileBase = base
        var counter = 2
        while existingPaths.contains(prefix + fileBase + ".md") {
            fileBase = "\(base) \(counter)"
            counter += 1
        }

        if !folder.isEmpty {
            _ = try await files.makeDirectory(
                connectorId: vault.connectorId,
                root: vault.root,
                path: folder
            )
        }

        let path = prefix + fileBase + ".md"
        let body = content ?? "# \(title.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
        let result = try await files.writeText(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path,
            content: body,
            ifMatch: ""
        )
        return WikiNoteSummary(
            path: path,
            title: fileBase,
            modified: Date(),
            size: result.bytesWritten
        )
    }

    func rename(
        _ vault: WikiVault,
        path: String,
        to newTitle: String,
        existingPaths: Set<String>
    ) async throws -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let prefix = folder.isEmpty || folder == "." ? "" : folder + "/"
        let base = WikiLinkParser.fileName(from: newTitle)
        var fileBase = base
        var counter = 2
        while existingPaths.contains(prefix + fileBase + ".md") {
            fileBase = "\(base) \(counter)"
            counter += 1
        }

        let destination = prefix + fileBase + ".md"
        _ = try await files.move(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path,
            destination: destination
        )
        return destination
    }

    @discardableResult
    func trash(_ vault: WikiVault, path: String) async throws -> V2WorkspacePathResult {
        try await files.trash(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path
        )
    }

    // MARK: - Trash

    /// Reads `.trash` through one walk. Creating the folder first keeps an
    /// empty trash and a never-used trash identical instead of surfacing a
    /// connector "directory not found" error.
    ///
    /// Each batch may carry a hidden `.aa-trash.json` manifest naming the roots
    /// that were moved (a directory stays one restorable row). A batch without
    /// a readable manifest falls back to the pre-manifest leaf listing.
    func trashSnapshot(_ vault: WikiVault) async throws -> WikiTrashSnapshot {
        _ = try await files.makeDirectory(
            connectorId: vault.connectorId,
            root: vault.root,
            path: ".trash"
        )
        let result = try await files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            path: ".trash",
            extensions: nil,
            includeDirs: true,
            skipHidden: false
        )
        let manifests = await Self.readTrashManifests(vault: vault, result: result, files: files)
        return WikiTrashParser.snapshot(from: result, manifests: manifests)
    }

    private static let trashManifestReadLimit = 100
    private static let trashManifestConcurrency = 6

    /// Reads the newest batches' manifests with a small in-flight window.
    /// Older batches skip the read and fall back to the leaf listing, so a
    /// long-lived trash never turns one screen open into dozens of serial RPCs.
    private static func readTrashManifests(
        vault: WikiVault,
        result: V2WorkspaceWalkResult,
        files: V2WorkspaceFilesService
    ) async -> [String: [String]] {
        var pathsByBatch: [String: String] = [:]
        for file in result.files {
            let parts = file.relativePath
                .replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard parts.count == 2,
                  parts[1] == WikiTrashParser.manifestName,
                  WikiTrashParser.batchDate(parts[0]) != nil
            else { continue }
            pathsByBatch[parts[0]] = ".trash/" + parts.joined(separator: "/")
        }
        let ordered = pathsByBatch.sorted { lhs, rhs in
            let left = WikiTrashParser.batchDate(lhs.key)
            let right = WikiTrashParser.batchDate(rhs.key)
            switch (left, right) {
            case let (leftDate?, rightDate?) where leftDate != rightDate:
                return leftDate > rightDate
            default:
                return lhs.key > rhs.key
            }
        }
        let items = ordered.prefix(trashManifestReadLimit).map { ($0.key, $0.value) }
        guard !items.isEmpty else { return [:] }

        var manifests: [String: [String]] = [:]
        await withTaskGroup(of: (String, [String]?).self) { group in
            var next = 0
            var inFlight = 0
            while next < items.count || inFlight > 0 {
                while inFlight < trashManifestConcurrency, next < items.count {
                    let (batch, path) = items[next]
                    next += 1
                    inFlight += 1
                    group.addTask {
                        do {
                            let response = try await files.readText(
                                connectorId: vault.connectorId,
                                root: vault.root,
                                path: path,
                                maxBytes: 64 * 1024
                            )
                            return (batch, WikiTrashParser.decodeManifest(response.content))
                        } catch {
                            // No manifest for this batch: the parser keeps the
                            // legacy leaf listing instead of dropping it.
                            return (batch, nil)
                        }
                    }
                }
                guard let (batch, roots) = await group.next() else { break }
                inFlight -= 1
                if let roots { manifests[batch] = roots }
            }
        }
        return manifests
    }

    /// Deletes batches that only hold their manifest (plus any abandoned upload
    /// sidecar) after a restore/purge. Without this the trash keeps invisible
    /// folders that no UI action can reach.
    func pruneEmptyTrashBatches(_ vault: WikiVault) async {
        guard let result = try? await files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            path: ".trash",
            extensions: nil,
            includeDirs: true,
            skipHidden: false
        ) else { return }
        for batch in WikiTrashParser.emptyBatchNames(from: result) {
            _ = try? await files.delete(
                connectorId: vault.connectorId,
                root: vault.root,
                path: ".trash/" + batch
            )
        }
    }

    func restore(
        _ vault: WikiVault,
        entry: WikiTrashEntry,
        destination: String
    ) async throws {
        let folder = WikiPathName.parent(of: destination)
        if !folder.isEmpty {
            _ = try await files.makeDirectory(
                connectorId: vault.connectorId,
                root: vault.root,
                path: folder
            )
        }
        _ = try await files.move(
            connectorId: vault.connectorId,
            root: vault.root,
            path: entry.trashedPath,
            destination: destination
        )
    }

    func purge(_ vault: WikiVault, entry: WikiTrashEntry) async throws {
        _ = try await files.delete(
            connectorId: vault.connectorId,
            root: vault.root,
            path: entry.trashedPath
        )
    }

    /// Full binary transfer for preview/share; the Web preview stays the
    /// default for text and PDF.
    func download(_ vault: WikiVault, path: String) async throws -> WorkspaceDownloadedFile {
        try await files.download(
            connectorId: vault.connectorId,
            root: vault.root,
            entry: V2WorkspaceEntry(
                name: WikiPathName.lastComponent(of: path),
                path: path,
                type: "file",
                size: nil,
                modifiedAt: nil
            )
        )
    }

    // MARK: - Folder and file operations

    func createFolder(_ vault: WikiVault, parent: String, name: String) async throws -> String {
        let path = WikiPathName.joined(parent, name)
        _ = try await files.makeDirectory(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path
        )
        return path
    }

    func moveItem(_ vault: WikiVault, path: String, toFolder folder: String) async throws -> String {
        let destination = WikiPathName.joined(folder, WikiPathName.lastComponent(of: path))
        guard destination != path else { return path }
        _ = try await files.move(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path,
            destination: destination
        )
        return destination
    }

    func renameItem(_ vault: WikiVault, path: String, newName: String) async throws -> String {
        let destination = WikiPathName.joined(WikiPathName.parent(of: path), newName)
        guard destination != path else { return path }
        _ = try await files.move(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path,
            destination: destination
        )
        return destination
    }

    // MARK: - Upload

    /// Streams one file into `folder/name` in 256 KiB blocks.
    ///
    /// Blocks land in a hidden `.aa-upload-<uuid>` sidecar and the finished
    /// file is moved to its real name, so a cancelled or failed upload never
    /// appears in the vault scan as a truncated attachment, and a name clash
    /// surfaces as `WikiFileError.nameConflict` before anything is replaced.
    func upload(
        _ vault: WikiVault,
        folder: String,
        name: String,
        data: Data,
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WikiPathName.isValidFileName(trimmed) else {
            throw WikiFileError.invalidName
        }
        guard WikiUploadPlan.isValid(size: data.count) else {
            throw WikiFileError.uploadTooLarge(name: trimmed)
        }
        let finalPath = WikiPathName.joined(folder, trimmed)
        let temporaryPath = WikiPathName.joined(
            folder,
            WikiUploadLimits.sidecarPrefix + UUID().uuidString
        )

        do {
            let chunks = WikiUploadPlan.chunks(size: data.count)
            for (index, range) in chunks.enumerated() {
                try Task.checkCancellation()
                _ = try await files.upload(
                    connectorId: vault.connectorId,
                    root: vault.root,
                    path: temporaryPath,
                    offset: range.lowerBound,
                    dataBase64: data.subdata(in: range).base64EncodedString(),
                    eof: index == chunks.count - 1,
                    overwrite: false
                )
                onProgress?(range.upperBound)
            }
            try Task.checkCancellation()
            _ = try await files.move(
                connectorId: vault.connectorId,
                root: vault.root,
                path: temporaryPath,
                destination: finalPath
            )
            return finalPath
        } catch {
            // The upload task is already cancelled/failed, so cleanup must run
            // in an unstructured task: a cancelled task's own network calls
            // are dropped before they start.
            Self.discardSidecar(files: files, vault: vault, temporaryPath: temporaryPath)
            if WikiFileErrorMapping.isAlreadyExists(error) {
                throw WikiFileError.nameConflict(path: finalPath)
            }
            throw error
        }
    }

    /// Moves a failed upload's hidden sidecar into `.trash`, then permanently
    /// deletes it there (the connector only allows permanent delete inside the
    /// trash). Unstructured on purpose; see the call site.
    private static func discardSidecar(
        files: V2WorkspaceFilesService,
        vault: WikiVault,
        temporaryPath: String
    ) {
        Task {
            guard let trashed = try? await files.trash(
                connectorId: vault.connectorId,
                root: vault.root,
                path: temporaryPath
            ) else { return }
            // Delete only the sidecar; the batch and its manifest stay for the
            // regular empty-batch sweep (`pruneEmptyTrashBatches`).
            let trashPath: String?
            if let batch = trashed.batch, let relative = trashed.relativePath {
                trashPath = ".trash/" + batch + "/" + relative
            } else {
                trashPath = trashed.path
            }
            guard let trashPath else { return }
            _ = try? await files.delete(
                connectorId: vault.connectorId,
                root: vault.root,
                path: trashPath
            )
        }
    }

    // MARK: - Scaffold

    /// Writes the template on the connector. Existing files are never
    /// overwritten (each write checks an empty `ifMatch`), so re-running after
    /// a partial failure finishes the scaffold without touching user edits.
    func scaffold(_ vault: WikiVault, template: WikiTemplate) async throws {
        _ = try await files.makeDirectory(
            connectorId: vault.connectorId,
            root: vault.root,
            path: "."
        )

        for folder in template.folders {
            _ = try await files.makeDirectory(
                connectorId: vault.connectorId,
                root: vault.root,
                path: folder
            )
        }

        for file in template.files {
            _ = try? await files.writeText(
                connectorId: vault.connectorId,
                root: vault.root,
                path: file.path,
                content: file.content,
                ifMatch: ""
            )
        }
    }

    // MARK: - Names

    static func title(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return (name as NSString).deletingPathExtension
    }
}
