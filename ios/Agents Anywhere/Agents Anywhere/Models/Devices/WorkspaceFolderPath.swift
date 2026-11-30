import Foundation

/// One clickable segment of a remote directory path. The root segment spells
/// "/" on POSIX and "C:" / "\\host\share" on Windows; the rest are names.
nonisolated struct WorkspaceFolderCrumb: Identifiable, Hashable, Sendable {
    let title: String
    /// The path handed back to `fs/list` when this segment is tapped.
    let path: String

    var id: String { path }
}

/// Why a folder name cannot be used. The view maps each case to localized
/// copy; the rules stay testable without SwiftUI.
nonisolated enum WorkspaceFolderNameProblem: Equatable, Sendable {
    case empty
    case dotEntry
    case invalidCharacters
    case tooLong
    case windowsReserved
}

/// Remote-path rules for the folder picker. The connector owns the device
/// filesystem, so this never touches the phone's file system: it only filters
/// listing entries, builds breadcrumbs, joins a new folder name, and rewrites
/// a confirmed path under the remote home into the `~` form. Path flavors are
/// detected the same way the server detects them (drive letter, leading "\\",
/// or a POSIX leading "/").
nonisolated enum WorkspaceFolderPath {
    /// The vault path `WikiModel.addVault` uses when the field is blank.
    /// The picker opens here too, so the row and the picker agree.
    static let defaultVaultRoot = "~/AgentsAnywhere/wiki"

    /// The `root` query value that resolves to the device's home directory.
    static let homeRoot = "~"

    /// The `root` query value for `fs/list`.
    static func browseRoot(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultVaultRoot : trimmed
    }

    /// A path that only means something on one device: an absolute POSIX path
    /// or a Windows drive/UNC path. `~` and relative paths move between
    /// devices unchanged. A drive prefix alone counts, matching the server's
    /// `_looks_like_windows_path` (`C:foo` is drive-relative, not POSIX).
    static func isDeviceSpecificPath(_ raw: String) -> Bool {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.range(of: "^[A-Za-z]:", options: .regularExpression) != nil { return true }
        if ProjectWorkspacePath.windowsAnchor(path) != nil { return true }
        return path.hasPrefix("/")
    }

    /// Rewrites a confirmed path under the device home as `~/<relative>` so the
    /// create flow stores the same string the user typed (and `addVault`'s
    /// exact-string dedupe hits). Both flavors use "/" after `~`: the
    /// connector expands `~` before joining, so `~/a/b` works on Windows too.
    ///
    /// Returns nil when home is unknown, the path is outside home, or home is
    /// a filesystem root (POSIX "/", a drive root like "C:", or a UNC share
    /// root). `~` expands to a user home, so a root here means the lookup did
    /// not find a real home; the absolute path is the safe answer.
    static func homeRelativePath(_ path: String, home: String?, windows: Bool) -> String? {
        guard let home, !path.isEmpty, !home.isEmpty else { return nil }
        var homeSlashes = home.replacingOccurrences(of: "\\", with: "/")
        while homeSlashes.count > 1 && homeSlashes.hasSuffix("/") {
            homeSlashes.removeLast()
        }
        guard !isRootHome(homeSlashes) else { return nil }
        let pathSlashes = path.replacingOccurrences(of: "\\", with: "/")
        guard pathSlashes.count >= homeSlashes.count else { return nil }

        let prefix = String(pathSlashes.prefix(homeSlashes.count))
        let matches = windows
            ? prefix.lowercased() == homeSlashes.lowercased()
            : prefix == homeSlashes
        guard matches else { return nil }

        let remainder = pathSlashes.dropFirst(homeSlashes.count)
        if remainder.isEmpty { return "~" }
        guard remainder.hasPrefix("/") else { return nil }
        let relative = remainder.dropFirst()
        return relative.isEmpty ? "~" : "~/" + relative
    }

    private static func isRootHome(_ slashes: String) -> Bool {
        if slashes == "/" { return true }
        if slashes.range(of: "^[A-Za-z]:$", options: .regularExpression) != nil { return true }
        return slashes.range(of: "^//[^/]+/[^/]+$", options: .regularExpression) != nil
    }

    /// Dotfiles are hidden in the picker even though `fs/list` returns them.
    static func isHidden(_ name: String) -> Bool {
        name.hasPrefix(".")
    }

    /// Only folders, dotfiles hidden, by localized name. Ties fall back to the
    /// full path so the order is stable when two folders share a name.
    static func visibleDirectories(_ entries: [V2WorkspaceEntry]) -> [V2WorkspaceEntry] {
        entries
            .filter { $0.isDirectory && !isHidden($0.name) }
            .sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                if order == .orderedSame { return $0.path < $1.path }
                return order == .orderedAscending
            }
    }

    /// The parent shown as ".. 上一级". nil at a filesystem root and for paths
    /// the connector resolves itself ("~", relative paths).
    static func parent(_ path: String) -> String? {
        ProjectWorkspacePath.parent(path)
    }

    /// Breadcrumb segments from the filesystem root to `path`.
    ///
    /// - POSIX: "/" then "home", "ubuntu", …
    /// - Windows drive: "C:" (path "C:/") then "Users", …
    /// - Windows UNC: "\\host\share" then the directory names.
    /// - Anything not absolute ("~", relative): one non-navigable segment.
    ///
    /// Windows segments carry forward slashes: the server normalizes with
    /// `ntpath` and the connector's `Path` accepts either separator, which
    /// keeps crumbs and `fs/mkdir` targets in one spelling.
    static func breadcrumbs(for rawPath: String) -> [WorkspaceFolderCrumb] {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return [] }

        if let anchor = ProjectWorkspacePath.windowsAnchor(path) {
            let normalized = path.replacingOccurrences(of: "\\", with: "/")
            let anchorPath = anchor.replacingOccurrences(of: "\\", with: "/")
            if anchorPath.hasSuffix(":/") {
                // Drive root, e.g. "C:/".
                let drive = String(anchorPath.prefix(2))
                var crumbs = [WorkspaceFolderCrumb(title: drive, path: drive + "/")]
                var current = drive + "/"
                for part in normalized.split(separator: "/").dropFirst() {
                    current += String(part)
                    crumbs.append(WorkspaceFolderCrumb(title: String(part), path: current))
                    current += "/"
                }
                return crumbs
            }
            // UNC share root, e.g. "//host/share/".
            let shares = anchorPath.split(separator: "/").map { String($0) }
            let root = "//" + shares.joined(separator: "/")
            let title = "\\\\" + shares.joined(separator: "\\")
            var crumbs = [WorkspaceFolderCrumb(title: title, path: root)]
            var current = root
            for part in normalized.split(separator: "/").dropFirst(shares.count) {
                current += "/" + part
                crumbs.append(WorkspaceFolderCrumb(title: String(part), path: current))
            }
            return crumbs
        }

        if path.hasPrefix("/") {
            var crumbs = [WorkspaceFolderCrumb(title: "/", path: "/")]
            var current = ""
            for part in path.split(separator: "/") {
                current += "/" + part
                crumbs.append(WorkspaceFolderCrumb(title: String(part), path: current))
            }
            return crumbs
        }

        return [WorkspaceFolderCrumb(title: path, path: path)]
    }

    /// Joins a new folder name under an existing absolute directory. nil when
    /// the directory is unknown (the Windows drive list has no path yet).
    static func appending(_ name: String, to directory: String) -> String? {
        let base = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        let normalized = ProjectWorkspacePath.windowsAnchor(base) == nil
            ? base
            : base.replacingOccurrences(of: "\\", with: "/")
        return normalized.hasSuffix("/") ? normalized + name : normalized + "/" + name
    }

    /// Name rules before `fs/mkdir`. The connector creates the folder the
    /// server resolves, so a name must never smuggle in another path segment.
    static func folderNameProblem(_ raw: String, windows: Bool) -> WorkspaceFolderNameProblem? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .empty }
        if name == "." || name == ".." { return .dotEntry }
        if name.unicodeScalars.count > 255 { return .tooLong }

        let alwaysInvalid: Set<Unicode.Scalar> = ["/", "\0"]
        if name.unicodeScalars.contains(where: { scalar in
            alwaysInvalid.contains(scalar) || scalar.value < 0x20
        }) {
            return .invalidCharacters
        }

        if windows {
            let windowsInvalid: Set<Character> = ["\\", ":", "*", "?", "\"", "<", ">", "|"]
            if name.contains(where: { windowsInvalid.contains($0) }) { return .invalidCharacters }
            // Windows drops trailing dots, so a folder created as "notes."
            // would come back as "notes" and never be found again.
            if name.hasSuffix(".") { return .invalidCharacters }
            let stem = name
                .split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map { String($0) } ?? name
            if windowsReservedNames.contains(stem.uppercased()) { return .windowsReserved }
        }
        return nil
    }

    static func isValidFolderName(_ raw: String, windows: Bool) -> Bool {
        folderNameProblem(raw, windows: windows) == nil
    }

    private static let windowsReservedNames: Set<String> = {
        var names: Set<String> = ["CON", "PRN", "AUX", "NUL"]
        for number in 1...9 {
            names.insert("COM\(number)")
            names.insert("LPT\(number)")
        }
        return names
    }()
}
