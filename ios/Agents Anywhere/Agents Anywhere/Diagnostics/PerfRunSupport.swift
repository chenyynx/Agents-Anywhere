import Foundation

/// Commands the perf harness accepts over `agents-anywhere://perf/...`.
///
/// The URL is the only control channel: iCTRL opens it, the app records a
/// scenario boundary, and the run file carries the same run id. Parsing stays
/// in ClientCore so the rules are unit-tested without a device.
nonisolated enum PerfRunCommand: Equatable, Sendable {
    case runBegin(runId: String, sessionId: String?)
    case runEnd(runId: String)
    case scenarioBegin(name: String)
    case scenarioEnd(name: String)
    case open(sessionId: String)
    case config(sessionId: String?)

    static func parse(_ url: URL) -> PerfRunCommand? {
        guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == "agents-anywhere",
            components.host?.lowercased() == "perf"
        else { return nil }
        let parts = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value {
                query[item.name] = value
            }
        }
        switch parts {
        case ["run", "begin"]:
            guard let runId = trimmedNonEmpty(query["run"]) else { return nil }
            return .runBegin(
                runId: runId,
                sessionId: trimmedNonEmpty(query["session"])
            )
        case ["run", "end"]:
            guard let runId = trimmedNonEmpty(query["run"]) else { return nil }
            return .runEnd(runId: runId)
        case ["scenario", "begin"]:
            guard let name = trimmedNonEmpty(query["name"]) else { return nil }
            return .scenarioBegin(name: name)
        case ["scenario", "end"]:
            guard let name = trimmedNonEmpty(query["name"]) else { return nil }
            return .scenarioEnd(name: name)
        case ["open"]:
            guard let sessionId = trimmedNonEmpty(query["session"]) else { return nil }
            return .open(sessionId: sessionId)
        case ["config"]:
            return .config(sessionId: trimmedNonEmpty(query["session"]))
        default:
            return nil
        }
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One 1 Hz frame window.
///
/// The display link only feeds timestamps, so the aggregation rules are
/// deterministic and testable. `hitches` counts frame gaps over the supplied
/// threshold (the probe uses 33.4 ms, the same two-60-Hz-frames definition as
/// `shell.tabs.frame` and `outline.frame`); `worstAtMs` is the gap's start
/// inside the window, which is what makes a stack sample or a nearby scene
/// marker attributable.
nonisolated struct PerfFrameWindow: Equatable, Sendable {
    struct Snapshot: Equatable, Sendable {
        let frames: Int
        let hitches: Int
        let worstMs: Double
        let worstAtMs: Double
        let fps: Double
        let elapsedMs: Double
    }

    private var lastTimestamp: TimeInterval?
    private var windowStart: TimeInterval?
    private var frames = 0
    private var hitches = 0
    private var worst: TimeInterval = 0
    private var worstAt: TimeInterval = 0

    mutating func begin(at timestamp: TimeInterval) {
        lastTimestamp = timestamp
        windowStart = timestamp
        frames = 0
        hitches = 0
        worst = 0
        worstAt = 0
    }

    /// Returns a snapshot when at least one second has elapsed. The first
    /// tick only establishes the baseline.
    mutating func record(
        timestamp: TimeInterval,
        hitchThreshold: TimeInterval
    ) -> Snapshot? {
        guard let lastTimestamp, let windowStart else {
            self.lastTimestamp = timestamp
            self.windowStart = timestamp
            return nil
        }
        let delta = timestamp - lastTimestamp
        self.lastTimestamp = timestamp
        frames += 1
        if delta > hitchThreshold {
            hitches += 1
            if delta > worst {
                worst = delta
                worstAt = timestamp
            }
        }
        let elapsed = timestamp - windowStart
        guard elapsed >= 1 else { return nil }
        let result = makeSnapshot(elapsed: elapsed, windowStart: windowStart)
        begin(at: timestamp)
        return result
    }

    /// Emits the tail of the current window (scenario/run end) without waiting
    /// for the next full second. Returns nil when no frame was observed.
    mutating func flush(at timestamp: TimeInterval) -> Snapshot? {
        guard let windowStart, frames > 0 else { return nil }
        let elapsed = max(timestamp - windowStart, 0.001)
        let result = makeSnapshot(elapsed: elapsed, windowStart: windowStart)
        begin(at: timestamp)
        return result
    }

    private func makeSnapshot(elapsed: TimeInterval, windowStart: TimeInterval) -> Snapshot {
        Snapshot(
            frames: frames,
            hitches: hitches,
            worstMs: worst * 1000,
            worstAtMs: worst > 0 ? max(0, (worstAt - windowStart) * 1000) : 0,
            fps: Double(frames) / elapsed,
            elapsedMs: elapsed * 1000
        )
    }
}

/// Run-file naming and rotation. Only the perf directory is touched; no
/// message content or session data is involved.
nonisolated enum PerfRunPaths {
    static let directoryName = "Perf"
    static let filePrefix = "perf-"
    static let fileExtension = "jsonl"
    static let retainedDays = 7
    static let keepLatest = 20

    static func directory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("ClientDiagnostics", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    static func fileURL(
        runId: String,
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        (directory ?? self.directory(fileManager: fileManager))
            .appendingPathComponent("\(filePrefix)\(safeRunId(runId)).\(fileExtension)")
    }

    /// Run ids arrive from a URL; keep them to a path-safe alphabet so a
    /// crafted value can never escape the perf directory.
    static func safeRunId(_ raw: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
        )
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            scalars.append(allowed.contains(scalar) ? scalar : "_")
        }
        var value = String(scalars)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        if value.isEmpty { value = "run" }
        return String(value.prefix(80))
    }

    /// Local run files, newest first. Used by the settings screen and the
    /// retry queue; only `perf-*.jsonl` entries are returned.
    static func localFiles(
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> [URL] {
        let root = directory ?? self.directory(fileManager: fileManager)
        guard let files = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return files
            .filter {
                $0.lastPathComponent.hasPrefix(filePrefix)
                    && $0.pathExtension == fileExtension
            }
            .sorted { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return left > right
            }
    }

    static func size(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// Runs the sweep off the main thread; called when a run starts.
    static func cleanupInBackground() {
        DispatchQueue.global(qos: .utility).async {
            cleanup()
        }
    }

    /// Delete only old `perf-*.jsonl` files: the directory may later hold
    /// unrelated diagnostics, which must never be swept by this helper.
    static func cleanup(
        directory: URL? = nil,
        fileManager: FileManager = .default,
        now: Date = Date(),
        olderThan days: Int = retainedDays,
        keepLatest: Int = keepLatest
    ) {
        let root = directory ?? self.directory(fileManager: fileManager)
        guard let files = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let candidates = files
            .filter {
                $0.lastPathComponent.hasPrefix(filePrefix)
                    && $0.pathExtension == fileExtension
            }
            .compactMap { url -> (URL, Date)? in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                return (url, values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
        let cutoff = now.addingTimeInterval(-Double(days) * 24 * 60 * 60)
        for (index, entry) in candidates.enumerated() {
            let (url, modified) = entry
            if index >= keepLatest || modified < cutoff {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}

nonisolated extension Notification.Name {
    /// Posted by the session model when the runtime status changes. The perf
    /// probe records it only for the session named by the run URL, so a
    /// window can be attributed to streaming/background work after the fact.
    static let perfRuntimeStatus = Notification.Name("agentsanywhere.perf.runtimeStatus")
    /// Posted by the shell when the selected tab changes; lets a run carry
    /// the page it was measuring.
    static let perfTabChanged = Notification.Name("agentsanywhere.perf.tabChanged")
    /// Posted by the hang watchdog after it captured a >2 s main-thread
    /// freeze. The probe copies the symbolized frames into the run file, so a
    /// run that froze carries its own stack instead of needing a separate
    /// diagnostics export.
    static let perfHang = Notification.Name("agentsanywhere.perf.hang")
}

/// Append-only JSONL writer for one run. All file work happens on a private
/// serial queue, so the display-link callback never blocks on disk.
nonisolated final class PerfRunFileWriter: @unchecked Sendable {
    let fileURL: URL
    private let maxBytes: Int
    private let queue = DispatchQueue(label: "agentsanywhere.perf-run.writer")
    private var handle: FileHandle?
    private var bytes = 0

    init(fileURL: URL, maxBytes: Int = 10 * 1024 * 1024) throws {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        _ = FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        self.handle = handle
    }

    func append(_ data: Data) {
        queue.async { [self] in
            guard let handle, bytes < maxBytes else { return }
            do {
                try handle.write(contentsOf: data)
                bytes += data.count
            } catch {
                // A failed write leaves the run file short; close() below is
                // still safe and the uploader will report the file it sees.
            }
        }
    }

    /// Waits for queued writes before closing, so the uploader reads a
    /// complete file.
    func close() {
        queue.sync {
            try? handle?.close()
            handle = nil
        }
    }
}

/// Stable JSONL encoding: one object per line, sorted keys, trailing newline.
nonisolated enum PerfJSON {
    static func line(_ fields: [String: Any]) -> Data? {
        guard
            JSONSerialization.isValidJSONObject(fields),
            var data = try? JSONSerialization.data(
                withJSONObject: fields,
                options: [.sortedKeys]
            )
        else { return nil }
        data.append(0x0A)
        return data
    }
}
