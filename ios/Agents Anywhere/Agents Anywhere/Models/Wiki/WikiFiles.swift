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

/// The hidden per-batch manifest written by the connector's `fs/trash`.
/// `roots` are the vault-relative paths that were actually moved (a file or a
/// whole directory), which is the only way to tell a trashed folder from a
/// single file deleted deep inside one.
nonisolated struct WikiTrashManifest: Decodable, Equatable, Sendable {
    let version: Int?
    let roots: [String]
}

/// Parses the flat `.trash` walk back into batches and legacy entries.
nonisolated enum WikiTrashParser {
    /// Must stay in sync with connector `TRASH_MANIFEST_NAME`; see
    /// docs/api/wiki.md.
    static let manifestName = ".aa-trash.json"

    static func decodeManifest(_ content: String) -> [String]? {
        guard let data = content.data(using: .utf8),
              let manifest = try? JSONDecoder().decode(WikiTrashManifest.self, from: data)
        else { return nil }
        let roots = sanitizeRoots(manifest.roots)
        return roots.isEmpty ? nil : roots
    }

    /// Manifest paths come from the connector; treat them as untrusted input
    /// and keep only vault-relative, non-escaping roots.
    static func sanitizeRoots(_ roots: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in roots {
            let normalized = raw.replacingOccurrences(of: "\\", with: "/")
            let parts = normalized.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { $0 != "." }
            guard !normalized.hasPrefix("/"),
                  !normalized.hasPrefix("~"),
                  !parts.isEmpty,
                  !parts.contains("..")
            else { continue }
            let clean = parts.joined(separator: "/")
            guard seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    /// Batches that hold nothing but their manifest (and possibly failed
    /// upload sidecars) after a restore/purge. Deleting these keeps `.trash`
    /// from accumulating unreachable folders. A manifest must be present:
    /// an empty directory without one may be a trash call still in progress.
    static func emptyBatchNames(from result: V2WorkspaceWalkResult) -> [String] {
        // A truncated walk may simply not have reached a batch's remaining
        // files; deleting it would permanently destroy them.
        guard !result.truncated else { return [] }
        let dirs = (result.dirs ?? []).map { normalize($0.relativePath) }
            .filter { !$0.isEmpty }
        let batchNames = Set(dirs.filter { !$0.contains("/") && batchDate($0) != nil })
        var filesByBatch: [String: [String]] = [:]
        for file in result.files {
            let relative = normalize(file.relativePath)
            let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard parts.count > 1, let first = parts.first,
                  batchNames.contains(first) else { continue }
            filesByBatch[first, default: []].append(parts.dropFirst().joined(separator: "/"))
        }
        var hasNestedDirectory = Set<String>()
        for dir in dirs {
            let parts = dir.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if parts.count > 1, let first = parts.first, batchNames.contains(first) {
                hasNestedDirectory.insert(first)
            }
        }
        return batchNames.filter { batch in
            let files = filesByBatch[batch] ?? []
            guard files.contains(manifestName), !hasNestedDirectory.contains(batch) else {
                return false
            }
            return files.allSatisfy { relative in
                relative == manifestName
                    || WikiPathName.lastComponent(of: relative)
                        .hasPrefix(WikiUploadLimits.sidecarPrefix)
            }
        }
        .sorted()
    }

    /// `manifests` maps a batch folder name to the roots recorded by the
    /// connector. Batches without a usable manifest keep the leaf-file
    /// behaviour used before manifests existed.
    static func snapshot(
        from result: V2WorkspaceWalkResult,
        manifests: [String: [String]] = [:]
    ) -> WikiTrashSnapshot {
        let dirs = (result.dirs ?? []).map { normalize($0.relativePath) }
            .filter { !$0.isEmpty }

        // A batch is normally a top-level directory, but an older connector or
        // a missing `includeDirs` must not make every trashed file vanish: a
        // timestamped first path component also proves a batch.
        var batchNames = Set(dirs.filter { !$0.contains("/") && batchDate($0) != nil })
        var rawFiles: [(relative: String, name: String, size: Int)] = []
        for file in result.files {
            let relative = normalize(file.relativePath)
            guard !relative.isEmpty,
                  !file.name.hasPrefix(WikiUploadLimits.sidecarPrefix)
            else { continue }
            let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if parts.count > 1, let first = parts.first, batchDate(first) != nil {
                batchNames.insert(first)
            }
            rawFiles.append((relative, file.name, file.size))
        }
        let batchDirectories = batchNames

        let files = rawFiles.filter { file in
            let parts = file.relative.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            // Batch metadata; never a user row. A nested `.aa-trash.json` is a
            // real trashed file and stays visible.
            return !(parts.count == 2
                && parts[1] == manifestName
                && batchDirectories.contains(parts[0]))
        }

        var manifestRoots: [String: [String]] = [:]
        for (batch, roots) in manifests where batchDirectories.contains(batch) {
            let clean = sanitizeRoots(roots)
            if !clean.isEmpty { manifestRoots[batch] = clean }
        }

        func isCovered(_ original: String, inBatch batch: String) -> Bool {
            guard let roots = manifestRoots[batch] else { return false }
            return roots.contains { root in
                original == root || original.hasPrefix(root + "/")
            }
        }

        var entries: [WikiTrashEntry] = []

        for file in files {
            let parts = file.relative.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard let first = parts.first else { continue }
            if parts.count > 1, batchDirectories.contains(first) {
                let original = parts.dropFirst().joined(separator: "/")
                // Manifest batches contribute their roots below; leftovers the
                // manifest does not cover (partial write, old batch) stay leaf
                // entries so nothing disappears.
                guard !isCovered(original, inBatch: first) else { continue }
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
            } else {
                // A file under a top-level directory that is neither a batch
                // nor a legacy stamp (hand-made trash layout). Keep it visible
                // and restorable to the vault root instead of dropping it.
                entries.append(
                    WikiTrashEntry(
                        trashedPath: ".trash/" + file.relative,
                        originalPath: nil,
                        name: file.name,
                        kind: .file,
                        size: file.size,
                        deletedAt: nil,
                        batch: nil,
                        isLegacy: true
                    )
                )
            }
        }

        // One manifest root is one deleted item: a directory keeps its files
        // (and restores with a single move), a file is one row.
        for (batch, roots) in manifestRoots {
            let deletedAt = batchDate(batch)
            for root in roots {
                let full = batch + "/" + root
                // With `dirs` missing, children still prove the root was a
                // directory; an empty directory can only be detected via dirs.
                let isDirectory = dirs.contains(full)
                    || files.contains { $0.relative.hasPrefix(full + "/") }
                if isDirectory {
                    let prefix = full + "/"
                    let sizes = files
                        .filter { $0.relative.hasPrefix(prefix) }
                        .map { $0.size }
                    entries.append(
                        WikiTrashEntry(
                            trashedPath: ".trash/" + full,
                            originalPath: root,
                            name: WikiPathName.lastComponent(of: root),
                            kind: .directory,
                            size: sizes.isEmpty ? nil : sizes.reduce(0, +),
                            deletedAt: deletedAt,
                            batch: batch,
                            isLegacy: false
                        )
                    )
                } else if let file = files.first(where: { $0.relative == full }) {
                    entries.append(
                        WikiTrashEntry(
                            trashedPath: ".trash/" + full,
                            originalPath: root,
                            name: WikiPathName.lastComponent(of: root),
                            kind: .file,
                            size: file.size,
                            deletedAt: deletedAt,
                            batch: batch,
                            isLegacy: false
                        )
                    )
                }
                // A root that no longer exists on disk is skipped.
            }
        }

        // Directories without any file below them become their own entry; a
        // parent of another empty directory is skipped so one trashed empty
        // folder does not produce a chain of rows. Manifest-covered
        // directories already have their row above.
        let fileRelatives = Set(files.map { $0.relative })
        let emptyDirectories = dirs
            .filter { dir in
                guard !batchDirectories.contains(dir) else { return false }
                let parts = dir.split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                guard !parts.contains(where: { $0.hasPrefix(WikiUploadLimits.sidecarPrefix) })
                else { return false }
                if parts.count > 1, let first = parts.first,
                   batchDirectories.contains(first) {
                    let relativeDir = parts.dropFirst().joined(separator: "/")
                    if isCovered(relativeDir, inBatch: first) {
                        return false
                    }
                    // A manifest root's ancestors are scaffolding the connector
                    // created to hold the real item; after that item is
                    // restored or purged they must not surface as empty rows.
                    if manifestRoots[first]?.contains(where: { $0.hasPrefix(relativeDir + "/") }) == true {
                        return false
                    }
                }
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

    /// File names the editor inserts are written into `[[...]]` / `![[...]]`
    /// syntax, where `#`, `|`, `[` and `]` are delimiters. Rename those at
    /// upload time rather than emitting a link the parser will split.
    static func editorSafeName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        let forbidden = CharacterSet(charactersIn: "#|[]")
        return trimmed.components(separatedBy: forbidden).joined(separator: "-")
    }

    /// Upload names come from the file picker, not the text field, so they
    /// still need a path/Windows-safe check: a backslash would turn into a
    /// subdirectory on a Windows connector.
    static func isValidFileName(_ rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        // The connector refuses this name inside the vault root because the
        // trash batch already reserves it for metadata.
        if name == WikiTrashParser.manifestName { return false }
        if name.hasSuffix(".") { return false }
        if name.rangeOfCharacter(from: forbidden) != nil { return false }
        return !name.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0)
        }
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
        if name == "." || name == ".." || name.hasPrefix(".") || name.hasSuffix(".")
            || name == WikiTrashParser.manifestName {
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
    /// Hidden in-progress upload name; must match connector
    /// `UPLOAD_SIDECAR_PREFIX`. The trash parser also hides leftovers that a
    /// failed cleanup may have moved into `.trash`.
    static let sidecarPrefix = ".aa-upload-"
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
            return String(localized: "名称包含非法字符。")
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
        // The app's own upload path throws this after the final move fails;
        // its zh-Hans text does not contain "already exists".
        if let error = error as? WikiFileError, case .nameConflict = error {
            return true
        }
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

    /// True when a write lost the optimistic-concurrency race.
    ///
    /// The current Server answers a refused `ifMatch` with a 412 whose detail
    /// carries `code: "stale"`; a connector body that returns the code inside
    /// an otherwise-OK response surfaces as `V2RuntimeError`. An older Server
    /// relays the connector exception as a bare 502 whose message names the
    /// conflict, so those phrases are matched only on 502 — an ordinary 502
    /// stays an ordinary failure.
    static func isStale(_ error: Error) -> Bool {
        if let error = error as? HTTPError, case let .server(status, message, _) = error {
            if status == 412 { return true }
            if error.serverCode == "stale" { return true }
            guard status == 502 else { return false }
            return legacyStalePhrases.contains {
                message.localizedCaseInsensitiveContains($0)
            }
        }
        if let error = error as? V2RuntimeError, error.code == "stale" { return true }
        if let error = error as? V2ClientFailure, error.code == "stale" { return true }
        return false
    }

    /// Connector text an older Server passed through inside its 502.
    private static let legacyStalePhrases = [
        "file changed on disk",
        "file already exists (create-only write)",
        "file disappeared (expected sha256=",
    ]

    static func message(for error: Error) -> String {
        if isAlreadyExists(error) {
            return String(localized: "同名项目已存在。")
        }
        if let error = error as? HTTPError, case let .server(_, message, _) = error,
           message.localizedCaseInsensitiveContains("unsupported local method")
            || message.localizedCaseInsensitiveContains("unsupported connector method") {
            return String(localized: "请更新设备上的 Connector 后重试。")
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
