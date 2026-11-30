import Foundation

// MARK: - File kinds

/// How the Wiki renders one non-note file. Pure name-based classification so
/// the list, the preview and the tests agree on what counts as an image.
nonisolated enum WikiFileKind: String, Sendable, CaseIterable {
    case markdown
    case image
    case pdf
    case text
    case audio
    case video
    case archive
    case other

    init(name: String) {
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "markdown", "mdown", "mkd":
            self = .markdown
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff":
            self = .image
        case "pdf":
            self = .pdf
        // SVG is vector XML: UIImage cannot decode it, and the Web preview
        // renders it correctly, so it stays on the text path.
        case "txt", "text", "csv", "json", "xml", "yaml", "yml", "log", "svg",
             "swift", "py", "js", "ts", "tsx", "jsx", "html", "css", "sh",
             "toml", "ini", "conf":
            self = .text
        case "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus":
            self = .audio
        case "mp4", "mov", "m4v", "avi", "mkv", "webm":
            self = .video
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar":
            self = .archive
        default:
            self = .other
        }
    }

    var isImage: Bool { self == .image }
    var isMarkdown: Bool { self == .markdown }
}

// MARK: - Attachments

/// One non-markdown file in the vault. Attachments ride the same scan as the
/// notes but never enter note counts, the graph or search.
nonisolated struct WikiAttachmentSummary: Identifiable, Equatable, Sendable, Hashable {
    let path: String
    let name: String
    let size: Int
    let modified: Date

    var id: String { path }
    var kind: WikiFileKind { WikiFileKind(name: name) }

    var folder: String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/")
    }
}

// MARK: - Trash

nonisolated enum WikiTrashKind: String, Sendable {
    case file
    case directory
}

/// One restorable item inside `.trash`.
///
/// A trashed *file* is always its own entry, even when it lived deep inside a
/// folder, because the connector preserves the relative path and restore must
/// put the file back exactly there. A directory entry therefore only appears
/// for a directory that contains no files (an empty trashed folder); deleting
/// a non-empty folder shows its files individually. Without a connector-side
/// manifest the two cases cannot be told apart, and leaf entries are the ones
/// that restore correctly.
nonisolated struct WikiTrashEntry: Identifiable, Equatable, Sendable, Hashable {
    /// Path relative to the vault root, always under `.trash/`.
    let trashedPath: String
    /// Original vault-relative path for the batch format; nil for legacy items.
    let originalPath: String?
    let name: String
    let kind: WikiTrashKind
    let size: Int?
    let deletedAt: Date?
    let batch: String?
    let isLegacy: Bool

    var id: String { trashedPath }
    var isDirectory: Bool { kind == .directory }

    /// Where a restore puts the item when nothing is in the way.
    var restorePath: String {
        if let originalPath, !originalPath.isEmpty { return originalPath }
        return name
    }
}

nonisolated struct WikiTrashGroup: Identifiable, Equatable, Sendable {
    let id: String
    /// Batch folder name for batch groups; nil for the legacy group.
    let batch: String?
    let deletedAt: Date?
    let isLegacy: Bool
    let entries: [WikiTrashEntry]
}

nonisolated struct WikiTrashSnapshot: Equatable, Sendable {
    let entries: [WikiTrashEntry]
    let groups: [WikiTrashGroup]

    var isEmpty: Bool { entries.isEmpty }
    static let empty = WikiTrashSnapshot(entries: [], groups: [])
}

/// Parses the flat `.trash` walk back into batches and legacy entries.
nonisolated enum WikiTrashParser {
    static func snapshot(from result: V2WorkspaceWalkResult) -> WikiTrashSnapshot {
        var files: [(relative: String, name: String, size: Int)] = []
        for file in result.files {
            let relative = normalize(file.relativePath)
            guard !relative.isEmpty else { continue }
            files.append((relative, file.name, file.size))
        }
        let dirs = (result.dirs ?? []).map { normalize($0.relativePath) }
            .filter { !$0.isEmpty }

        let batchDirectories = Set(dirs.filter { !$0.contains("/") && batchDate($0) != nil })
        var entries: [WikiTrashEntry] = []

        for file in files {
            let parts = file.relative.split(separator: "/").map(String.init)
            guard let first = parts.first else { continue }
            if parts.count > 1, batchDirectories.contains(first) {
                let original = parts.dropFirst().joined(separator: "/")
                let name = WikiPathName.lastComponent(of: original)
                entries.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + file.relative,
                        originalPath: original,
                        name: name,
                        kind: .file,
                        size: file.size,
                        deletedAt: batchDate(first),
                        batch: first,
                        isLegacy: false
                    )
                )
            } else if parts.count == 1 {
                let legacy = legacyRemainder(file.name)
                entries.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + file.relative,
                        originalPath: nil,
                        name: legacy.name,
                        kind: .file,
                        size: file.size,
                        deletedAt: legacy.date,
                        batch: nil,
                        isLegacy: true
                    )
                )
            }
        }

        // Directories without any file below them become their own entry; a
        // parent of another empty directory is skipped so one trashed empty
        // folder does not produce a chain of rows.
        let fileRelatives = Set(files.map(\.relative))
        let emptyDirectories = dirs
            .filter { dir in
                guard !batchDirectories.contains(dir) else { return false }
                let withSlash = dir + "/"
                return !fileRelatives.contains { $0.hasPrefix(withSlash) }
            }
            .sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }

        for dir in emptyDirectories {
            let parts = dir.split(separator: "/").map(String.init)
            guard let first = parts.first else { continue }
            // Keep only the shallowest empty directory: a trashed empty folder
            // should be one row, not a row per nested empty child.
            if emptyDirectories.contains(where: { other in
                other != dir && dir.hasPrefix(other + "/")
            }) {
                continue
            }
            if parts.count > 1, batchDirectories.contains(first) {
                let original = parts.dropFirst().joined(separator: "/")
                entries.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + dir,
                        originalPath: original,
                        name: WikiPathName.lastComponent(of: original),
                        kind: .directory,
                        size: nil,
                        deletedAt: batchDate(first),
                        batch: first,
                        isLegacy: false
                    )
                )
            } else if parts.count == 1 {
                let legacy = legacyRemainder(first)
                entries.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + dir,
                        originalPath: nil,
                        name: legacy.name,
                        kind: .directory,
                        size: nil,
                        deletedAt: legacy.date,
                        batch: nil,
                        isLegacy: true
                    )
                )
            }
        }

        entries.sort { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return lhs.trashedPath.localizedStandardCompare(rhs.trashedPath) == .orderedAscending
        }

        var batchEntries: [String: [WikiTrashEntry]] = [:]
        var legacyEntries: [WikiTrashEntry] = []
        for entry in entries {
            if let batch = entry.batch {
                batchEntries[batch, default: []].append(entry)
            } else {
                legacyEntries.append(entry)
            }
        }

        var groups: [WikiTrashGroup] = batchEntries.map { batch, entries in
            WikiTrashGroup(
                id: batch,
                batch: batch,
                deletedAt: batchDate(batch),
                isLegacy: false,
                entries: entries
            )
        }
        groups.sort { lhs, rhs in
            switch (lhs.deletedAt, rhs.deletedAt) {
            case let (left?, right?) where left != right:
                return left > right
            case (nil, _?):
                return false
            case (_?, nil):
                return true
            default:
                return lhs.id.localizedStandardCompare(rhs.id) == .orderedDescending
            }
        }
        if !legacyEntries.isEmpty {
            groups.append(
                WikiTrashGroup(
                    id: "legacy",
                    batch: nil,
                    deletedAt: nil,
                    isLegacy: true,
                    entries: legacyEntries
                )
            )
        }
        return WikiTrashSnapshot(entries: entries, groups: groups)
    }

    /// `yyyyMMdd-HHmmss`, optionally followed by the `-2` collision suffix.
    static func batchDate(_ name: String) -> Date? {
        var stamp = String(name.prefix(15))
        guard stamp.count == 15 else { return nil }
        let dash = stamp.index(stamp.startIndex, offsetBy: 8)
        guard stamp[dash] == "-" else { return nil }
        stamp.remove(at: dash)
        return date(fromStamp: stamp)
    }

    /// Splits a legacy `.trash` name (`时间戳-名字`, with the old `-N-` collision
    /// suffix) into its date and display name.
    static func legacyRemainder(_ name: String) -> (date: Date?, name: String) {
        guard let date = batchDate(name) else { return (nil, name) }
        var rest = String(name.dropFirst(15))
        if rest.hasPrefix("-") { rest.removeFirst() }
        if let range = rest.range(of: "^[0-9]+-", options: .regularExpression) {
            rest.removeSubrange(range)
        }
        return (date, rest.isEmpty ? name : rest)
    }

    private static func date(fromStamp stamp: String) -> Date? {
        guard stamp.count == 14, stamp.allSatisfy(\.isNumber) else { return nil }
        let digits = Array(stamp)
        func number(_ start: Int, _ length: Int) -> Int? {
            Int(String(digits[start..<(start + length)]))
        }
        guard let year = number(0, 4),
              let month = number(4, 2),
              let day = number(6, 2),
              let hour = number(8, 2),
              let minute = number(10, 2),
              let second = number(12, 2)
        else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: components)
    }

    private static func normalize(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
    }
}

// MARK: - Paths and names

nonisolated enum WikiNameIssue: Equatable, Sendable {
    case empty
    case invalidCharacters
    case reserved
    case duplicate

    var message: String {
        switch self {
        case .empty:
            return String(localized: "名称不能为空。")
        case .invalidCharacters:
            return String(localized: "名称不能包含斜杠、冒号、星号、问号等符号或控制字符。")
        case .reserved:
            return String(localized: "这个名称不能使用。")
        case .duplicate:
            return String(localized: "这个位置已有同名项目。")
        }
    }
}

/// Vault-relative path helpers shared by rename, move, restore and upload.
nonisolated enum WikiPathName {
    private static let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")

    static func parent(of path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/")
    }

    static func lastComponent(of path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
    }

    /// `name.ext` → (`name`, `ext`); a dotfile such as `.env` keeps its whole
    /// name as the base and has no extension.
    static func splitExtension(_ name: String) -> (base: String, extension: String) {
        let ns = name as NSString
        return (ns.deletingPathExtension, ns.pathExtension)
    }

    static func joined(_ folder: String, _ name: String) -> String {
        folder.isEmpty ? name : folder + "/" + name
    }

    /// First path components directly under `folder` (files or subfolders),
    /// so a name backed only by a deeper path still counts as occupied.
    static func occupiedNames(in folder: String, existing: Set<String>) -> Set<String> {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var names = Set<String>()
        for path in existing {
            guard path.hasPrefix(prefix) else { continue }
            let rest = path.dropFirst(prefix.count)
            guard let first = rest.split(separator: "/").first else { continue }
            names.insert(String(first))
        }
        return names
    }

    /// `名字 2.ext`, `名字 3.ext`, … never colliding with `occupied` (compared
    /// case-insensitively, because the connector may run on a case-insensitive
    /// filesystem).
    static func availableName(_ name: String, occupied: Set<String>) -> String {
        let folded = Set(occupied.map { $0.lowercased() })
        if !folded.contains(name.lowercased()) { return name }
        let parts = splitExtension(name)
        var counter = 2
        while true {
            let candidate = parts.extension.isEmpty
                ? "\(parts.base) \(counter)"
                : "\(parts.base) \(counter).\(parts.extension)"
            if !folded.contains(candidate.lowercased()) { return candidate }
            counter += 1
        }
    }

    static func availablePath(_ path: String, existing: Set<String>) -> String {
        let folder = parent(of: path)
        let name = availableName(lastComponent(of: path), occupied: occupiedNames(in: folder, existing: existing))
        return joined(folder, name)
    }

    static func isOccupied(_ path: String, existing: Set<String>) -> Bool {
        existing.contains(path) || existing.contains { $0.hasPrefix(path + "/") }
    }

    /// Instant feedback for the new-folder and rename fields. `folder` is where
    /// the item will live; `ignoring` lets a rename keep its own current name.
    static func validate(
        _ rawName: String,
        folder: String,
        existing: Set<String>,
        ignoring: String? = nil
    ) -> WikiNameIssue? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .empty }
        if name == "." || name == ".." || name.hasPrefix(".") || name.hasSuffix(".") {
            return .reserved
        }
        if name.rangeOfCharacter(from: forbidden) != nil
            || name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return .invalidCharacters
        }
        var occupied = occupiedNames(in: folder, existing: existing)
        if let ignoring {
            for candidate in occupied where candidate.lowercased() == ignoring.lowercased() {
                occupied.remove(candidate)
            }
        }
        if occupied.contains(where: { $0.lowercased() == name.lowercased() }) {
            return .duplicate
        }
        return nil
    }
}

// MARK: - Uploads

nonisolated enum WikiUploadLimits {
    /// One HTTP block; the connector allows up to 512 KiB, the client stays at
    /// 256 KiB so a slow link can still make progress between calls.
    static let chunkSize = 256 * 1024
    static let maxFileSize = 100 * 1024 * 1024
}

nonisolated enum WikiUploadPlan {
    /// Byte ranges for one file, in order. An empty file still needs one empty
    /// final block so the connector sees `eof`.
    static func chunks(size: Int) -> [Range<Int>] {
        guard size > 0 else { return [0..<0] }
        var ranges: [Range<Int>] = []
        var offset = 0
        while offset < size {
            let upper = min(offset + WikiUploadLimits.chunkSize, size)
            ranges.append(offset..<upper)
            offset = upper
        }
        return ranges
    }

    static func isValid(size: Int) -> Bool {
        size >= 0 && size <= WikiUploadLimits.maxFileSize
    }
}

nonisolated struct WikiUploadFile: Sendable {
    let name: String
    let data: Data

    init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

nonisolated struct WikiUploadItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case waiting
        case uploading(progress: Double)
        case failed(String)
        case conflict
        case done
        case cancelled

        var isActive: Bool {
            switch self {
            case .waiting, .uploading:
                return true
            case .failed, .conflict, .done, .cancelled:
                return false
            }
        }
    }

    let id: UUID
    var name: String
    let folder: String
    var state: State

    var progress: Double? {
        if case let .uploading(progress) = state { return progress }
        return nil
    }
}

nonisolated struct WikiTrashFailure: Identifiable, Equatable, Sendable {
    let entry: WikiTrashEntry
    let message: String

    var id: String { entry.id }
}

// MARK: - Errors

nonisolated enum WikiFileError: LocalizedError, Equatable {
    case invalidName
    case uploadTooLarge(name: String)
    case nameConflict(path: String)
    case notInTrash(path: String)
    case emptySelection

    var errorDescription: String? {
        switch self {
        case .invalidName:
            return String(localized: "名称不能为空，且不能包含路径分隔符。")
        case let .uploadTooLarge(name):
            return String(format: String(localized: "「%@」超过 100 MB，无法上传。"), name)
        case let .nameConflict(path):
            return String(format: String(localized: "这个位置已有同名项目：%@"), path)
        case .notInTrash:
            return String(localized: "只能永久删除回收站里的项目。")
        case .emptySelection:
            return String(localized: "请先选择项目。")
        }
    }
}

/// Turns connector/server failures into text a person can act on. Connector
/// exceptions arrive as server 502s whose detail keeps the connector message,
/// so "already exists" is matched on the message, not on an HTTP status.
nonisolated enum WikiFileErrorMapping {
    static func isAlreadyExists(_ error: Error) -> Bool {
        if let error = error as? V2RuntimeError, error.code == "FileExistsError" {
            return true
        }
        if let error = error as? V2ClientFailure {
            if error.code == "FileExistsError" { return true }
            return error.message.localizedCaseInsensitiveContains("already exists")
        }
        if let error = error as? HTTPError, case let .server(_, message, _) = error {
            return message.localizedCaseInsensitiveContains("already exists")
        }
        return error.localizedDescription.localizedCaseInsensitiveContains("already exists")
    }

    static func message(for error: Error) -> String {
        if isAlreadyExists(error) {
            return String(localized: "同名项目已存在。")
        }
        if let error = error as? HTTPError {
            switch error {
            case let .server(status, message, _):
                if status == 409 {
                    return String(localized: "设备当前离线，请稍后重试。")
                }
                if message.isEmpty {
                    return String(localized: "设备上的操作没有完成，请重试。")
                }
                return message
            case .unauthorized:
                return String(localized: "登录已失效，请重新登录。")
            default:
                break
            }
        }
        if let failure = error as? V2ClientFailure {
            switch failure.kind {
            case .offline:
                return String(localized: "网络不可用，请检查连接后重试。")
            case .timeout:
                return String(localized: "设备响应超时，请重试。")
            case .cancelled:
                return String(localized: "操作已取消。")
            default:
                break
            }
        }
        let message = error.localizedDescription
        if message.isEmpty {
            return String(localized: "操作没有完成，请重试。")
        }
        return message
    }
}
