import Foundation

struct V2WorkspaceFilesService {
    let connectorAPI: any V2ConnectorAPIProtocol
    let serverURL: URL

    /// Reads one directory from the connector through the server RPC boundary.
    func directory(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspaceDirectory {
        let response = try await connectorAPI.listWorkspaceFiles(
            connectorId: connectorId,
            request: V2WorkspaceFilesListRequest(root: ProjectWorkspacePath.requestRoot(root, path: path), path: path)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let directory = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The workspace directory is unavailable.")
            )
        }
        return directory
    }

    func readText(connectorId: V2ConnectorID, root: String, path: String, maxBytes: Int = 1_048_576) async throws -> V2WorkspaceTextResponse {
        guard (1...4_194_304).contains(maxBytes) else { throw V2BusinessError.invalidPageSize }
        return try await connectorAPI.readWorkspaceText(
            connectorId: connectorId, root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceTextRequest(path: path, maxBytes: maxBytes)
        )
    }

    // MARK: - Wiki

    func walk(
        connectorId: V2ConnectorID,
        root: String,
        path: String = ".",
        extensions: [String]? = ["md"],
        includeLinks: Bool = false,
        includeDirs: Bool = false,
        skipHidden: Bool = true,
        maxFiles: Int = 20_000
    ) async throws -> V2WorkspaceWalkResult {
        let response = try await connectorAPI.walkWorkspaceFiles(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceWalkRequest(
                path: path,
                extensions: extensions,
                maxFiles: maxFiles,
                skipHidden: skipHidden,
                includeLinks: includeLinks,
                includeDirs: includeDirs
            )
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The workspace directory is unavailable.")
            )
        }
        return result
    }

    func writeText(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        content: String,
        ifMatch: String?
    ) async throws -> V2WorkspaceWriteResult {
        let response = try await connectorAPI.writeWorkspaceText(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceWriteRequest(path: path, content: content, ifMatch: ifMatch)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The file could not be written.")
            )
        }
        return result
    }

    func makeDirectory(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let response = try await connectorAPI.makeWorkspaceDirectory(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceMkdirRequest(path: path)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The directory could not be created.")
            )
        }
        return result
    }

    func move(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        destination: String
    ) async throws -> V2WorkspacePathResult {
        let response = try await connectorAPI.moveWorkspaceFile(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceMoveRequest(path: path, destination: destination)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The file could not be moved.")
            )
        }
        return result
    }

    func trash(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let response = try await connectorAPI.trashWorkspaceFile(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceTrashRequest(path: path)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The file could not be moved to the trash.")
            )
        }
        return result
    }

    /// Permanently removes one path inside `.trash`; the connector refuses
    /// everything else, so callers must only pass trash entries.
    func delete(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let response = try await connectorAPI.deleteWorkspaceFile(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceDeleteRequest(path: path)
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The item could not be deleted.")
            )
        }
        return result
    }

    /// One base64 block of a chunked upload. The caller owns offsets and `eof`.
    func upload(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        offset: Int,
        dataBase64: String,
        eof: Bool,
        overwrite: Bool
    ) async throws -> V2WorkspaceUploadResult {
        let response = try await connectorAPI.uploadWorkspaceFile(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: path),
            request: V2WorkspaceUploadRequest(
                path: path,
                offset: offset,
                dataBase64: dataBase64,
                eof: eof,
                overwrite: overwrite
            )
        )
        if let error = response.error, !response.ok { throw error }
        guard response.ok, let result = response.result else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The file could not be uploaded.")
            )
        }
        return result
    }

    /// Explicit export/open-in action uses the full binary transfer, including for
    /// text files. The size-limited Web text preview is never used as a download.
    func download(connectorId: V2ConnectorID, root: String, entry: V2WorkspaceEntry) async throws -> WorkspaceDownloadedFile {
        guard entry.isFile else { throw V2BusinessError.workspaceEntryNotPreviewable }
        return try await connectorAPI.downloadWorkspaceFile(
            connectorId: connectorId, root: ProjectWorkspacePath.requestRoot(root, path: entry.path), path: entry.path)
    }

    /// Creates a one-use scoped token and returns the existing Web file-preview route.
    ///
    /// `embedded` marks the in-app WebView: the Web preview page may serve a
    /// compact skin for it (the setting page previews that route). The system
    /// browser keeps the full Web page, so "open in browser" passes false.
    func previewURL(
        connectorId: V2ConnectorID,
        root: String,
        entry: V2WorkspaceEntry,
        location: SessionFileReference? = nil,
        embedded: Bool = true
    ) async throws -> URL {
        guard entry.isFile else { throw V2BusinessError.workspaceEntryNotPreviewable }
        let token = try await connectorAPI.createWorkspaceFilePreviewToken(
            connectorId: connectorId,
            root: ProjectWorkspacePath.requestRoot(root, path: entry.path),
            request: V2WorkspaceFileReadRequest(path: entry.path)
        )
        return try makePreviewURL(previewToken: token.previewToken, name: entry.name,
                                  location: location, embedded: embedded)
    }

    private func makePreviewURL(previewToken: String, name: String,
                                location: SessionFileReference?,
                                embedded: Bool) throws -> URL {
        let rootURL = URL(string: "/", relativeTo: serverURL)?.absoluteURL ?? serverURL
        guard var components = URLComponents(url: rootURL, resolvingAgainstBaseURL: false) else {
            throw V2BusinessError.invalidWorkspacePreviewURL
        }
        var fragmentComponents = URLComponents()
        fragmentComponents.queryItems = [
            URLQueryItem(name: "previewToken", value: previewToken),
            URLQueryItem(name: "name", value: name),
        ]
        if embedded {
            fragmentComponents.queryItems?.append(URLQueryItem(name: "embedded", value: "1"))
        }
        if let line = location?.line { fragmentComponents.queryItems?.append(URLQueryItem(name: "line", value: String(line))) }
        if let column = location?.column { fragmentComponents.queryItems?.append(URLQueryItem(name: "column", value: String(column))) }
        guard let query = fragmentComponents.percentEncodedQuery else {
            throw V2BusinessError.invalidWorkspacePreviewURL
        }
        components.query = nil
        components.percentEncodedFragment = "/preview?\(query)"
        guard let url = components.url else {
            throw V2BusinessError.invalidWorkspacePreviewURL
        }
        return url
    }
}
