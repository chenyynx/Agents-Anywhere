import Foundation
import UIKit

/// Owns the `agents-anywhere://perf/...` control channel and the upload of a
/// finished run file to the Perf Lab session.
///
/// The upload intentionally reuses the normal user-attachment endpoint: a
/// run file is staged in a session's storage but never becomes a timeline
/// message, so the agent is not involved. The session id is configured once
/// with `agents-anywhere://perf/config?session=sess_...` (or the settings
/// screen). A local file is deleted only after the server accepted it.
@MainActor
final class PerfRunController {
    static let shared = PerfRunController()

    /// Perf Lab is storage-only. Keep the id in defaults so the app can upload
    /// after a relaunch without another configuration step.
    nonisolated static let sessionKey = "perf.lab.sessionId"
    /// Kill switch for automatic uploads. Recording still works; files stay
    /// local and can be retried after the switch is turned back on.
    nonisolated static let uploadEnabledKey = "perf.upload.enabled"
    nonisolated static let lastResultKey = "perf.last.result"
    nonisolated static let lastRunKey = "perf.last.run"
    nonisolated static let lastTimeKey = "perf.last.time"
    nonisolated static let lastDetailKey = "perf.last.detail"

    private weak var appState: AppState?
    private var inFlight: Set<String> = []

    private init() {}

    var isRecording: Bool { PerfRunProbe.shared.isRecording }

    func handle(_ url: URL, appState: AppState) {
        self.appState = appState
        guard let command = PerfRunCommand.parse(url) else { return }
        switch command {
        case .config(let sessionId):
            if let sessionId {
                UserDefaults.standard.set(sessionId, forKey: Self.sessionKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.sessionKey)
            }
            ClientDiagnosticsLog.shared.record(
                kind: "perf.config",
                detail: ["session": sessionId ?? ""],
                dedupe: true
            )
        case .runBegin(let runId, let sessionId):
            PerfRunProbe.shared.beginRun(runId: runId, sessionId: sessionId)
        case .runEnd(let runId):
            guard let fileURL = PerfRunProbe.shared.endRun() else {
                ClientDiagnosticsLog.shared.record(
                    kind: "perf.run",
                    detail: ["result": "end_ignored", "run": runId],
                    dedupe: true
                )
                return
            }
            upload(fileURL: fileURL, runId: runId)
        case .scenarioBegin(let name):
            PerfRunProbe.shared.beginScenario(name)
        case .scenarioEnd(let name):
            PerfRunProbe.shared.endScenario(name: name)
        case .open(let sessionId):
            appState.chatSelection = .session(sessionId)
        }
    }

    // MARK: - Manual control

    /// Starts a run without iCTRL. The settings screen uses this as a
    /// fallback when the automation channel is unavailable.
    @discardableResult
    func startManualRun() -> String {
        let runId = "manual-\(Int(Date().timeIntervalSince1970))"
        PerfRunProbe.shared.beginRun(runId: runId)
        Self.record(result: "recording", runId: runId, detail: "manual")
        return runId
    }

    func stopManualRun(appState: AppState) {
        self.appState = appState
        guard let fileURL = PerfRunProbe.shared.endRun() else { return }
        upload(fileURL: fileURL, runId: runId(from: fileURL))
    }

    // MARK: - Retry

    /// Retries files left behind by an upload failure or a disabled upload.
    /// Called when the app becomes active; a run still being recorded is
    /// skipped so a partial file is never uploaded.
    func retryPendingUploads(appState: AppState) {
        self.appState = appState
        guard !PerfRunProbe.shared.isRecording else { return }
        guard Self.uploadEnabled else { return }
        guard UserDefaults.standard.string(forKey: Self.sessionKey)?.isEmpty == false else {
            return
        }
        for file in PerfRunPaths.localFiles() {
            upload(fileURL: file, runId: runId(from: file))
        }
    }

    // MARK: - Upload

    private func upload(fileURL: URL, runId: String) {
        let path = fileURL.path
        guard !inFlight.contains(path) else { return }
        guard Self.uploadEnabled else {
            ClientDiagnosticsLog.shared.record(
                kind: "perf.upload",
                detail: ["result": "skipped", "reason": "disabled", "run": runId],
                dedupe: true
            )
            return
        }
        guard let sessionId = UserDefaults.standard
            .string(forKey: Self.sessionKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !sessionId.isEmpty
        else {
            ClientDiagnosticsLog.shared.record(
                kind: "perf.upload",
                detail: ["result": "skipped", "reason": "no_session", "run": runId],
                dedupe: true
            )
            Self.record(result: "skipped", runId: runId, detail: "no_session")
            return
        }
        guard let services = appState?.nativeChatServices else {
            ClientDiagnosticsLog.shared.record(
                kind: "perf.upload",
                detail: ["result": "skipped", "reason": "services_unavailable", "run": runId],
                dedupe: true
            )
            Self.record(result: "skipped", runId: runId, detail: "services_unavailable")
            return
        }
        inFlight.insert(path)
        Task { @MainActor in
            defer { inFlight.remove(path) }
            do {
                let data = try await Task.detached(priority: .utility) {
                    try Self.finalizedData(fileURL: fileURL, runId: runId)
                }.value
                guard !data.isEmpty else {
                    ClientDiagnosticsLog.shared.record(
                        kind: "perf.upload",
                        detail: ["result": "failed", "reason": "empty", "run": runId],
                        dedupe: false
                    )
                    Self.record(result: "failed", runId: runId, detail: "empty")
                    return
                }
                let attachment = V2LocalAttachment(
                    fileId: "perf-\(runId)",
                    name: fileURL.lastPathComponent,
                    mediaType: "application/x-ndjson",
                    data: data,
                    sha256: nil
                )
                _ = try await services.attachments.upload(
                    sessionId: sessionId,
                    attachments: [attachment]
                )
                try? FileManager.default.removeItem(at: fileURL)
                ClientDiagnosticsLog.shared.record(
                    kind: "perf.upload",
                    detail: [
                        "result": "ok",
                        "run": runId,
                        "bytes": String(data.count),
                    ],
                    dedupe: false
                )
                Self.record(
                    result: "ok",
                    runId: runId,
                    detail: "\(data.count) bytes"
                )
            } catch {
                ClientDiagnosticsLog.shared.record(
                    kind: "perf.upload",
                    detail: [
                        "result": "failed",
                        "run": runId,
                        "error": String(describing: error),
                    ],
                    dedupe: false
                )
                Self.record(
                    result: "failed",
                    runId: runId,
                    detail: String(describing: error)
                )
            }
        }
    }

    /// A run killed by the OS has no `perf.run.end`; append an explicit
    /// abandoned marker before uploading so the analyzer can distinguish it
    /// from a complete run rather than silently treating it as valid.
    private nonisolated static func finalizedData(
        fileURL: URL,
        runId: String
    ) throws -> Data {
        var data = try Data(contentsOf: fileURL)
        let complete = String(decoding: data, as: UTF8.self)
            .contains("\"kind\":\"perf.run.end\"")
        guard !complete else { return data }
        let marker: [String: Any] = [
            "kind": "perf.run.abandoned",
            "runId": runId,
            "reason": "app_terminated",
            "ts": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let line = PerfJSON.line(marker) else { return data }
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        try handle.close()
        data.append(line)
        return data
    }

    private func runId(from fileURL: URL) -> String {
        let stem = fileURL.deletingPathExtension().lastPathComponent
        guard stem.hasPrefix(PerfRunPaths.filePrefix) else { return stem }
        return String(stem.dropFirst(PerfRunPaths.filePrefix.count))
    }

    // MARK: - Preferences and last result

    static var uploadEnabled: Bool {
        UserDefaults.standard.object(forKey: uploadEnabledKey) as? Bool ?? true
    }

    static func setUploadEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: uploadEnabledKey)
    }

    private static func record(result: String, runId: String, detail: String) {
        let defaults = UserDefaults.standard
        defaults.set(result, forKey: lastResultKey)
        defaults.set(runId, forKey: lastRunKey)
        defaults.set(
            ISO8601DateFormatter().string(from: Date()),
            forKey: lastTimeKey
        )
        defaults.set(detail, forKey: lastDetailKey)
    }
}
