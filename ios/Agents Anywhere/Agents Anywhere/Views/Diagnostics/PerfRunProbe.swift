import Foundation
import QuartzCore
import UIKit

/// Records one perf run into `Application Support/ClientDiagnostics/Perf/`.
///
/// iCTRL opens the `agents-anywhere://perf/...` links that bracket a run and
/// its scenarios; this probe is the instrument between those markers. It never
/// touches message content: run ids, frame gaps, page/status context and
/// device state only.
///
/// The display link is alive only while a run is active. Outside a run the
/// probe does no work.
@MainActor
final class PerfRunProbe: NSObject {
    static let shared = PerfRunProbe()

    private var displayLink: CADisplayLink?
    private var writer: PerfRunFileWriter?
    private var fileURL: URL?
    private var runId: String?
    private var targetSessionId: String?
    private var scenario: String?
    private var scenarioStartedAt: TimeInterval = 0
    private var runStartedAt: TimeInterval = 0
    private var window = PerfFrameWindow()
    private var hitchThreshold: TimeInterval = 2.0 / 60.0
    private var maxFPS = 60
    private var isRunning = false
    private var isForeground = true
    private var runtimeStatus: String?
    private var currentTab: String?
    private var observers: [NSObjectProtocol] = []

    private let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private override init() {
        super.init()
    }

    var isRecording: Bool { isRunning }
    var currentFileURL: URL? { fileURL }

    // MARK: - Run lifecycle

    func beginRun(runId rawRunId: String, sessionId: String? = nil) {
        guard !isRunning else { return }
        let url = PerfRunPaths.fileURL(runId: rawRunId)
        do {
            let writer = try PerfRunFileWriter(fileURL: url)
            self.writer = writer
            fileURL = url
            runId = rawRunId
            targetSessionId = sessionId
            scenario = nil
            runtimeStatus = nil
            currentTab = nil
            isForeground = UIApplication.shared.applicationState == .active
            maxFPS = max(UIScreen.main.maximumFramesPerSecond, 60)
            // Two 60 Hz frames, the same definition `shell.tabs.frame` and
            // `outline.frame` use, so the three probes stay comparable.
            hitchThreshold = 1.0 / 30.0
            runStartedAt = CACurrentMediaTime()
            isRunning = true
            window.begin(at: runStartedAt)
            write([
                "kind": "perf.run.begin",
                "runId": rawRunId,
                "session": sessionId ?? "",
                "build": Self.buildNumber,
                "appVersion": Self.appVersion,
                "os": UIDevice.current.systemVersion,
                "model": UIDevice.current.model,
                "maxFPS": maxFPS,
                "hitchMs": rounded(hitchThreshold * 1000),
                "thermal": Self.thermalDescription,
                "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
            ])
            startDisplayLink()
            observeContext()
            PerfRunPaths.cleanupInBackground()
        } catch {
            ClientDiagnosticsLog.shared.record(
                kind: "perf.run",
                detail: ["result": "begin_failed", "error": String(describing: error)],
                dedupe: true
            )
            reset()
        }
    }

    /// Stops the run, flushes the tail window and returns the complete file.
    @discardableResult
    func endRun() -> URL? {
        guard isRunning, let url = fileURL else { return nil }
        if scenario != nil {
            endScenario()
        }
        let now = CACurrentMediaTime()
        if let snapshot = window.flush(at: now) {
            writeFrame(snapshot)
        }
        write([
            "kind": "perf.run.end",
            "runId": runId ?? "",
            "durationMs": rounded((now - runStartedAt) * 1000),
        ])
        stopDisplayLink()
        removeObservers()
        writer?.close()
        writer = nil
        let finished = url
        reset()
        return finished
    }

    // MARK: - Scenarios

    func beginScenario(_ name: String) {
        guard isRunning else { return }
        if scenario != nil {
            endScenario()
        }
        let now = CACurrentMediaTime()
        window.begin(at: now)
        scenario = name
        scenarioStartedAt = now
        write([
            "kind": "perf.scenario.begin",
            "runId": runId ?? "",
            "scenario": name,
            "session": targetSessionId ?? "",
            "tab": currentTab ?? "",
            "status": runtimeStatus ?? "",
        ])
    }

    func endScenario(name: String? = nil) {
        guard isRunning, let current = scenario else { return }
        if let name, name != current { return }
        let now = CACurrentMediaTime()
        if let snapshot = window.flush(at: now) {
            writeFrame(snapshot)
        }
        write([
            "kind": "perf.scenario.end",
            "runId": runId ?? "",
            "scenario": current,
            "durationMs": rounded((now - scenarioStartedAt) * 1000),
            "session": targetSessionId ?? "",
            "tab": currentTab ?? "",
            "status": runtimeStatus ?? "",
        ])
        scenario = nil
        window.begin(at: now)
    }

    // MARK: - Frames

    private func startDisplayLink() {
        stopDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60, maximum: 120, preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        guard isRunning else { return }
        guard let snapshot = window.record(
            timestamp: link.timestamp,
            hitchThreshold: hitchThreshold
        ) else { return }
        writeFrame(snapshot)
    }

    private func writeFrame(_ snapshot: PerfFrameWindow.Snapshot) {
        write([
            "kind": "perf.frame",
            "runId": runId ?? "",
            "scenario": scenario ?? "",
            "session": targetSessionId ?? "",
            "tab": currentTab ?? "",
            "status": runtimeStatus ?? "",
            "fg": isForeground,
            "frames": snapshot.frames,
            "hitches": snapshot.hitches,
            "worstMs": rounded(snapshot.worstMs),
            "worstAtMs": rounded(snapshot.worstAtMs),
            "fps": rounded(snapshot.fps),
            "ms": rounded(snapshot.elapsedMs),
        ])
    }

    // MARK: - Context observers

    private func observeContext() {
        removeObservers()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isForeground = false
                self.write(["kind": "perf.app.background", "runId": self.runId ?? ""])
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isForeground = true
                self.write(["kind": "perf.app.foreground", "runId": self.runId ?? ""])
            }
        })
        observers.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.write([
                    "kind": "perf.thermal",
                    "runId": self?.runId ?? "",
                    "thermal": Self.thermalDescription,
                    "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
                ])
            }
        })
        observers.append(center.addObserver(
            forName: .perfRuntimeStatus,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let session = note.userInfo?["session"] as? String,
                      !session.isEmpty,
                      session == self.targetSessionId
                else { return }
                let status = note.userInfo?["status"] as? String ?? "-"
                self.runtimeStatus = status
                self.write([
                    "kind": "perf.runtime",
                    "runId": self.runId ?? "",
                    "session": session,
                    "status": status,
                ])
            }
        })
        observers.append(center.addObserver(
            forName: .perfTabChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let tab = note.userInfo?["tab"] as? String ?? "-"
                self.currentTab = tab
                self.write([
                    "kind": "perf.tab",
                    "runId": self.runId ?? "",
                    "tab": tab,
                ])
            }
        })
        observers.append(center.addObserver(
            forName: .perfHang,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.write([
                    "kind": "perf.hang",
                    "runId": self.runId ?? "",
                    "ms": note.userInfo?["ms"] ?? 0,
                    "frames": note.userInfo?["frames"] ?? [String](),
                ])
            }
        })
        observeKeyboard(center)
    }

    private func observeKeyboard(_ center: NotificationCenter) {
        let show = UIResponder.keyboardWillShowNotification
        let hide = UIResponder.keyboardWillHideNotification
        for (name, phase) in [(show, "show"), (hide, "hide")] {
            observers.append(center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let userInfo = note.userInfo
                    let duration = (userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?
                        .doubleValue ?? 0
                    let curve = (userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?
                        .intValue ?? 0
                    let frame = (userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                    self.write([
                        "kind": "perf.keyboard",
                        "runId": self.runId ?? "",
                        "phase": phase,
                        "durationMs": self.rounded(duration * 1000),
                        "curve": curve,
                        "height": self.rounded(Double(frame?.height ?? 0)),
                    ])
                }
            })
        }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    // MARK: - File I/O

    private func write(_ fields: [String: Any]) {
        var payload = fields
        payload["ts"] = timestampFormatter.string(from: Date())
        payload["mono"] = CACurrentMediaTime()
        guard let data = PerfJSON.line(payload) else { return }
        writer?.append(data)
    }

    private func reset() {
        displayLink = nil
        writer = nil
        fileURL = nil
        runId = nil
        targetSessionId = nil
        scenario = nil
        runtimeStatus = nil
        currentTab = nil
        isRunning = false
        window = PerfFrameWindow()
        observers.removeAll()
    }

    // MARK: - Device metadata

    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private static var thermalDescription: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func rounded(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }
}
