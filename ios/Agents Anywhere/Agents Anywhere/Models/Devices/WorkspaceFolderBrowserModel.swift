import Foundation
import Observation

/// Which kind of failure the picker should explain. `fs/list` reports
/// filesystem errors as RPC messages (HTTP 502 from the server) and an offline
/// connector as 409, so this reads both the status and the message instead of
/// assuming one shape.
nonisolated enum WorkspaceFolderErrorKind: Equatable, Sendable {
    case permission
    case offline
    case other

    static func classify(_ error: Error) -> WorkspaceFolderErrorKind {
        if let http = error as? HTTPError, case let .server(status, message, _) = http {
            if status == 409 { return .offline }
            return looksLikePermission(message) ? .permission : .other
        }
        if let runtime = error as? V2RuntimeError {
            return looksLikePermission(runtime.message) || looksLikePermission(runtime.code ?? "")
                ? .permission
                : .other
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain,
           ns.code == Int(POSIXErrorCode.EACCES.rawValue)
            || ns.code == Int(POSIXErrorCode.EPERM.rawValue) {
            return .permission
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError {
            return .permission
        }
        return looksLikePermission(error.localizedDescription) ? .permission : .other
    }

    private static func looksLikePermission(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("permission")
            || lower.contains("denied")
            || lower.contains("not permitted")
            || text.contains("权限")
    }
}

/// One directory load for the folder picker: a single `fs/list` call, folders
/// only. A monotonic revision drops a slower, older response so A→B taps
/// cannot repaint B with A's listing.
@MainActor @Observable
final class WorkspaceFolderBrowserModel {
    private(set) var directories: [V2WorkspaceEntry] = []
    private(set) var resolvedPath = ""
    private(set) var targetPath: String?
    private(set) var targetType: String?
    private(set) var isLoading = false
    private(set) var isTruncated = false
    private(set) var errorMessage: String?
    private(set) var errorKind: WorkspaceFolderErrorKind = .other
    /// The device home's resolved absolute path, resolved once when the picker
    /// opens. Confirmed paths under it go back to the create flow as `~/…`;
    /// nil (unresolved or failed) simply means the absolute path is used.
    private(set) var remoteHome: String?
    @ObservationIgnored private var revision = 0

    /// The path the confirm button would return. A failed load or a
    /// non-directory target never confirms the nearest existing parent by
    /// accident: the user must see the folder they are choosing.
    var selectablePath: String? {
        guard errorMessage == nil, !isLoading else { return nil }
        guard targetType == nil || targetType == "directory" else { return nil }
        guard ProjectWorkspacePath.key(resolvedPath, deviceOS: nil) != nil else { return nil }
        return resolvedPath
    }

    /// A requested path that does not exist; the picker offers to create it
    /// (the connector's `fs/mkdir` creates missing parents).
    var missingTarget: String? {
        guard errorMessage == nil, targetType == "missing" else { return nil }
        return targetPath
    }

    var canCreateFolder: Bool {
        guard errorMessage == nil, !isLoading else { return false }
        guard targetType == nil || targetType == "directory" else { return false }
        return !resolvedPath.isEmpty
    }

    /// Resolves the device home through the same `fs/list` call the browser
    /// uses. A failure is silent: the picker still works with absolute paths,
    /// it only cannot shorten them to `~`. `fs/list` answers the nearest
    /// existing ancestor when the target is missing, so only a directory
    /// result counts as home.
    func loadHome(connectorId: V2ConnectorID, service: V2WorkspaceFilesService) async {
        do {
            let directory = try await service.directory(
                connectorId: connectorId,
                root: WorkspaceFolderPath.homeRoot,
                path: "."
            )
            try Task.checkCancellation()
            let resolved = (directory.targetType == nil || directory.targetType == "directory")
                && !directory.path.isEmpty
            remoteHome = resolved ? directory.path : nil
            ClientDiagnosticsLog.shared.record(
                kind: "wiki.folder.home",
                detail: ["ok": resolved ? "1" : "0"],
                dedupe: true
            )
        } catch {
            remoteHome = nil
            guard !Task.isCancelled else { return }
            ClientDiagnosticsLog.shared.record(
                kind: "wiki.folder.home",
                detail: ["ok": "0"],
                dedupe: true
            )
        }
    }

    /// Reads and filters one directory through the workspace-files service.
    /// On failure the previous listing stays readable (the user can still go
    /// back through the breadcrumbs) but confirmation is revoked.
    func load(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        service: V2WorkspaceFilesService
    ) async {
        revision += 1
        let request = revision
        isLoading = true
        errorMessage = nil
        errorKind = .other
        targetPath = nil
        targetType = nil
        defer { if request == revision { isLoading = false } }

        do {
            let directory = try await service.directory(
                connectorId: connectorId,
                root: root,
                path: path
            )
            try Task.checkCancellation()
            guard request == revision else { return }
            resolvedPath = directory.path
            isTruncated = directory.truncated == true
            targetPath = directory.targetPath
            targetType = directory.targetType
            directories = WorkspaceFolderPath.visibleDirectories(directory.entries)
        } catch {
            guard request == revision, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            errorKind = WorkspaceFolderErrorKind.classify(error)
        }
    }
}
