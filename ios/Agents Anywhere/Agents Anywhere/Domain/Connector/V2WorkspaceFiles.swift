import Foundation

nonisolated struct V2WorkspaceFilesListRequest: Encodable, Hashable {
    let root: String
    let path: String
}

nonisolated struct V2WorkspaceFileReadRequest: Encodable, Hashable {
    let path: String
}

nonisolated struct V2WorkspaceDirectoryResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2WorkspaceDirectory?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspaceDirectory: Decodable, Hashable {
    let path: String
    let entries: [V2WorkspaceEntry]
    let truncated: Bool?
    let targetPath: String?
    let targetType: String?
}

nonisolated struct V2WorkspaceEntry: Decodable, Identifiable, Hashable {
    let name: String
    let path: String
    let type: String
    let size: Int?
    let modifiedAt: String?

    var id: String { path }
    var isDirectory: Bool { type == "directory" }
    var isFile: Bool { type == "file" }
}

nonisolated struct V2WorkspaceFilePreviewToken: Decodable, Hashable {
    let previewToken: String
    let expiresAt: String
    let serverTime: String
}

nonisolated struct V2WorkspaceFileReadResponse: Decodable {
    let ok: Bool
    let result: V2WorkspaceFileTransfer?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspaceFileTransfer: Decodable {
    let name: String
    let size: Int64
    let downloadUrl: String
}

nonisolated struct V2WorkspaceTextRequest: Encodable, Hashable {
    let path: String
    var maxBytes: Int = 1_048_576
}

nonisolated struct V2WorkspaceTextResponse: Decodable, Hashable {
    let path: String
    let name: String
    let size: Int
    let sha256: String
    let encoding: String
    let content: String
    let truncated: Bool
    let binary: Bool
    let serverTime: String
}

// MARK: - Wiki scan / write

nonisolated struct V2WorkspaceWalkRequest: Encodable, Hashable {
    let path: String
    let extensions: [String]?
    let maxFiles: Int
    let skipHidden: Bool
    /// Opt-in: the connector also parses each `.md` file's raw `[[...]]` targets
    /// into `links`. Off by default, so directory browsing never reads bodies.
    var includeLinks: Bool = false
    /// Opt-in: the result also carries every visited folder (empty ones too)
    /// in `dirs`. Off by default to keep the old response shape.
    var includeDirs: Bool = false
}

nonisolated struct V2WorkspaceWalkResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2WorkspaceWalkResult?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspaceWalkResult: Decodable, Hashable {
    let path: String
    let files: [V2WorkspaceWalkFile]
    let truncated: Bool
    /// Present only when the request asked for folders (`includeDirs`); an
    /// older connector omits it even when asked.
    let dirs: [V2WorkspaceWalkDir]?
}

nonisolated struct V2WorkspaceWalkFile: Decodable, Identifiable, Hashable {
    let path: String
    let relativePath: String
    let name: String
    let size: Int
    let modifiedMs: Int64
    /// Raw `[[...]]` targets, deduped by normalized form. Absent unless the
    /// request asked for links or a file could not be read.
    let links: [String]?

    var id: String { relativePath }
}

nonisolated struct V2WorkspaceWalkDir: Decodable, Hashable {
    let path: String
    let relativePath: String
}

nonisolated struct V2WorkspaceWriteRequest: Encodable, Hashable {
    let path: String
    let content: String
    var encoding: String = "utf8"
    let ifMatch: String?
}

nonisolated struct V2WorkspaceWriteResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2WorkspaceWriteResult?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspaceWriteResult: Decodable, Hashable {
    let path: String
    let encoding: String
    let bytesWritten: Int
    let sha256: String
}

nonisolated struct V2WorkspaceMkdirRequest: Encodable, Hashable {
    let path: String
}

nonisolated struct V2WorkspaceMoveRequest: Encodable, Hashable {
    let path: String
    let destination: String
}

nonisolated struct V2WorkspaceTrashRequest: Encodable, Hashable {
    let path: String
}

nonisolated struct V2WorkspaceDeleteRequest: Encodable, Hashable {
    let path: String
}

nonisolated struct V2WorkspaceUploadRequest: Encodable, Hashable {
    let path: String
    /// Bytes already written; the first block uses 0.
    let offset: Int
    let dataBase64: String
    let eof: Bool
    let overwrite: Bool
}

nonisolated struct V2WorkspaceUploadResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2WorkspaceUploadResult?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspaceUploadResult: Decodable, Hashable {
    let path: String
    let size: Int
    let done: Bool
}

nonisolated struct V2WorkspacePathResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2WorkspacePathResult?
    let error: V2RuntimeError?
}

nonisolated struct V2WorkspacePathResult: Decodable, Hashable {
    let path: String?
    let previousPath: String?
    /// Batch-trash extras; absent on older connectors.
    let relativePath: String?
    let batch: String?
    /// Present on `fs/delete` responses.
    let deleted: Bool?
}
