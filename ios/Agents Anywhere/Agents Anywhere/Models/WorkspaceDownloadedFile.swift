import Foundation

/// Owns one temporary export until the system picker/activity sheet is dismissed.
/// Download bytes stay on disk rather than being loaded into the timeline cache.
nonisolated final class WorkspaceDownloadedFile: Identifiable, @unchecked Sendable {
    let url: URL
    private let directory: URL
    var id: URL { url }

    init(moving source: URL, name: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.directoryPrefix)\(UUID().uuidString)", isDirectory: true)
        let component = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "_")
        let safeName = component.isEmpty || [".", ".."].contains(component) ? "download" : component
        url = directory.appendingPathComponent(safeName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: source, to: url)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            #endif
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// The prefix every export directory carries under `tmp/`.
    static let directoryPrefix = "aa-file-"

    /// Removes export directories a previous process left behind: `deinit`
    /// never runs when the app is killed or crashes while a share sheet is
    /// up, and iOS does not promise to purge `tmp/` on its own. Call once at
    /// launch, before any export of this process exists — every directory
    /// found then belongs to a dead process. `excluding` is for callers that
    /// sweep later and must keep live exports; `createdBefore` (the launch
    /// time) keeps any export this process made before the sweep ran.
    @discardableResult
    static func sweepLeftovers(in temporary: URL = FileManager.default.temporaryDirectory,
                               excluding live: Set<URL> = [],
                               createdBefore cutoff: Date? = nil) -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: temporary, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        let kept = Set(live.map(\.standardizedFileURL.path))
        var removed = 0
        for entry in entries where entry.lastPathComponent.hasPrefix(directoryPrefix) {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey])
            guard values?.isDirectory == true,
                  !kept.contains(entry.standardizedFileURL.path) else { continue }
            if let cutoff, let created = values?.creationDate, created >= cutoff { continue }
            if (try? FileManager.default.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}
