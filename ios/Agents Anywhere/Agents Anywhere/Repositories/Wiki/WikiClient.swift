import Foundation

/// Thin Wiki layer over the connector workspace-file API.
///
/// The connector owns the files; this type only maps wire values to the small
/// Wiki models. Writes are hash-guarded (`ifMatch`) so a note changed by the
/// agent between read and save comes back as a conflict instead of being
/// silently overwritten.
nonisolated struct WikiScanResult: Sendable {
    /// One metadata scan: the notes plus folder-only paths (empty folders
    /// included, so an untouched 收件箱 still renders).
    let notes: [WikiNoteSummary]
    let directories: [String]
}

nonisolated struct WikiClient {
    let files: V2WorkspaceFilesService

    // MARK: - Reads

    func scan(_ vault: WikiVault) async throws -> WikiScanResult {
        let result = try await files.walk(
            connectorId: vault.connectorId,
            root: vault.root,
            extensions: ["md"],
            includeDirs: true
        )
        return Self.scanResult(from: result)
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

    static func scanResult(from result: V2WorkspaceWalkResult) -> WikiScanResult {
        let notes = result.files
            .map(Self.summary)
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        let directories = (result.dirs ?? []).map {
            $0.relativePath.replacingOccurrences(of: "\\", with: "/")
        }
        return WikiScanResult(notes: notes, directories: directories)
    }

    static func graphData(from result: V2WorkspaceWalkResult) -> WikiGraphData {
        let notes = result.files
            .map(Self.summary)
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

    private static func summary(_ file: V2WorkspaceWalkFile) -> WikiNoteSummary {
        let relative = file.relativePath.replacingOccurrences(of: "\\", with: "/")
        return WikiNoteSummary(
            path: relative,
            title: title(for: relative),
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
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "This note is too large to edit.")
            )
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

    func trash(_ vault: WikiVault, path: String) async throws {
        _ = try await files.trash(
            connectorId: vault.connectorId,
            root: vault.root,
            path: path
        )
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
