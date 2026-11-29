import Foundation

/// How the wiki orders folders and notes. The choice is global on the phone and
/// survives launches. Folder rows always stay above note rows at the same level,
/// the way a file tree is normally read.
nonisolated enum WikiSortOrder: String, CaseIterable, Identifiable, Sendable {
    case nameAscending
    case nameDescending
    case modifiedNewest
    case modifiedOldest
    /// Top-level domain order set by dragging on the home page. Sub-levels
    /// fall back to name order; the model applies the saved top-level order.
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nameAscending: return "名称 A→Z"
        case .nameDescending: return "名称 Z→A"
        case .modifiedNewest: return "最近修改"
        case .modifiedOldest: return "最早修改"
        case .manual: return "自定义顺序"
        }
    }

    func notes(_ notes: [WikiNoteSummary]) -> [WikiNoteSummary] {
        switch self {
        case .nameAscending, .manual:
            return notes.sorted {
                let result = $0.title.localizedStandardCompare($1.title)
                return result == .orderedSame
                    ? $0.path.localizedStandardCompare($1.path) == .orderedAscending
                    : result == .orderedAscending
            }
        case .nameDescending:
            return notes.sorted {
                let result = $0.title.localizedStandardCompare($1.title)
                return result == .orderedSame
                    ? $0.path.localizedStandardCompare($1.path) == .orderedDescending
                    : result == .orderedDescending
            }
        case .modifiedNewest:
            return notes.sorted { $0.modified > $1.modified }
        case .modifiedOldest:
            return notes.sorted { $0.modified < $1.modified }
        }
    }

    func folders(_ nodes: [WikiTreeNode]) -> [WikiTreeNode] {
        switch self {
        case .nameAscending, .manual:
            return nodes.sorted {
                let result = $0.name.localizedStandardCompare($1.name)
                return result == .orderedSame
                    ? $0.path.localizedStandardCompare($1.path) == .orderedAscending
                    : result == .orderedAscending
            }
        case .nameDescending:
            return nodes.sorted {
                let result = $0.name.localizedStandardCompare($1.name)
                return result == .orderedSame
                    ? $0.path.localizedStandardCompare($1.path) == .orderedDescending
                    : result == .orderedDescending
            }
        case .modifiedNewest:
            return nodes.sorted {
                if $0.latestModified != $1.latestModified {
                    return $0.latestModified > $1.latestModified
                }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        case .modifiedOldest:
            return nodes.sorted {
                if $0.latestModified != $1.latestModified {
                    return $0.latestModified < $1.latestModified
                }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        }
    }
}

/// One folder in the vault tree. `notes` are the notes directly inside it;
/// `children` are its subfolders. Both are already sorted by `WikiSortOrder`.
nonisolated struct WikiTreeNode: Identifiable, Equatable, Sendable {
    let path: String
    let name: String
    let notes: [WikiNoteSummary]
    let children: [WikiTreeNode]
    /// Notes in this folder and everything below it.
    let noteCount: Int
    /// Subfolders in this folder and everything below it (the folder itself is
    /// not counted).
    let folderCount: Int
    let latestModified: Date

    var id: String { path }
}

/// Builds the folder tree from the flat note scan. Folders that only exist as
/// intermediate path components (no notes directly inside) still appear, which
/// is what makes deep vaults readable.
///
/// `directories` carries the folder-only paths from a directory-aware walk
/// (`includeDirs`), relative to the vault root. Those folders appear even when
/// they contain no notes. The default empty list keeps the notes-only tree
/// exactly as before.
nonisolated enum WikiTree {
    static func nodes(
        notes: [WikiNoteSummary],
        base: String = "",
        sort: WikiSortOrder,
        directories: [String] = []
    ) -> [WikiTreeNode] {
        final class Builder {
            let path: String
            let name: String
            var children: [String: Builder] = [:]
            var notes: [WikiNoteSummary] = []

            init(path: String, name: String) {
                self.path = path
                self.name = name
            }
        }

        let root = Builder(path: base, name: "")
        let prefix = base.isEmpty ? "" : base + "/"

        for note in notes {
            guard note.folder == base || note.folder.hasPrefix(prefix) else { continue }
            if note.folder == base {
                root.notes.append(note)
                continue
            }

            let relative = String(note.folder.dropFirst(prefix.count))
            var node = root
            var path = base
            for component in relative.split(separator: "/") {
                let name = String(component)
                path = path.isEmpty ? name : path + "/" + name
                if let child = node.children[name] {
                    node = child
                } else {
                    let child = Builder(path: path, name: name)
                    node.children[name] = child
                    node = child
                }
            }
            node.notes.append(note)
        }

        // Folders the file walk returned but that hold no notes. Walking the
        // components creates any missing ancestors as well, so a single deep
        // path is enough to make the whole chain visible.
        for directory in directories {
            let normalized = normalizedDirectory(directory)
            guard !normalized.isEmpty, normalized != ".", normalized != base else { continue }
            guard base.isEmpty || normalized.hasPrefix(prefix) else { continue }
            let relative = base.isEmpty ? normalized : String(normalized.dropFirst(prefix.count))
            guard !relative.isEmpty else { continue }

            var node = root
            var path = base
            for component in relative.split(separator: "/") {
                let name = String(component)
                path = path.isEmpty ? name : path + "/" + name
                if let child = node.children[name] {
                    node = child
                } else {
                    let child = Builder(path: path, name: name)
                    node.children[name] = child
                    node = child
                }
            }
        }

        func convert(_ builder: Builder) -> WikiTreeNode {
            let convertedChildren = builder.children.values.map { convert($0) }
            let directNotes = sort.notes(builder.notes)
            let children = sort.folders(convertedChildren)
            let latest = [
                directNotes.map(\.modified).max(),
                children.map(\.latestModified).max()
            ]
            .compactMap { $0 }
            .max() ?? .distantPast

            return WikiTreeNode(
                path: builder.path,
                name: builder.name,
                notes: directNotes,
                children: children,
                noteCount: directNotes.count + children.reduce(0) { $0 + $1.noteCount },
                folderCount: children.count + children.reduce(0) { $0 + $1.folderCount },
                latestModified: latest
            )
        }

        return sort.folders(root.children.values.map { convert($0) })
    }

    /// The connector returns OS separators and may include a leading `./`;
    /// the tree keys folders with `/` like the note scan does.
    private static func normalizedDirectory(_ path: String) -> String {
        var value = path.replacingOccurrences(of: "\\", with: "/")
        while value.hasPrefix("./") { value.removeFirst(2) }
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
