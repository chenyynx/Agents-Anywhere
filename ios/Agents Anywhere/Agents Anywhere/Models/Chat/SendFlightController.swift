import CoreGraphics
import Foundation
import Observation

#if canImport(UIKit)
import UIKit
#endif

/// One optimistic send's fly-in: the copy of the user bubble that travels from
/// the composer's text to the pending row, mirroring the official
/// `ClaudeTranscriptUI.SendFlight` (1023 static analysis, see
/// `aa-test/claude-ios-re/EVIDENCE/round-s23/`): a 0.1 s easeOut fill, then
/// `Spring(duration: 0.36, bounce: 0.15)`, with the real row hidden until the
/// copy lands.
///
/// The official flight reads the row's frame from the list; AA reads it from
/// the pending row's own bubble (`CodeUserBubble.onBubbleFrame`), because the
/// custom collection layout has no seat/anchor API. The row is hidden but
/// still participates in layout, so the send's single bottom follow is
/// unchanged.
@MainActor
@Observable
final class SendFlightController {
    struct Environment {
        var reduceMotion: Bool
        var voiceOver: Bool
        var lowPowerMode: Bool
    }

    struct Flight: Identifiable {
        let id: UUID
        let sessionID: String
        let pendingID: String
        let text: String
        /// Window coordinates: the composer text's used rect, expanded by the
        /// bubble's padding. The copy's text starts exactly where the field's
        /// text started, so the hand-off has no jump.
        let source: CGRect
        /// Window coordinates reported by the pending row's bubble.
        var target: CGRect?
    }

    private(set) var flight: Flight?
    /// The pending row hidden while `flight` is airborne.
    private(set) var hiddenPendingID: String?
    /// Two waits guard the landing: one debounces on the row's reported
    /// frame (the keyboard's dismissal keeps moving it), the other is a hard
    /// deadline for a row that never reports.
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    /// The live flags; tests inject them instead of touching the system.
    @ObservationIgnored var environmentProvider: () -> Environment = {
        SendFlightController.currentEnvironment
    }

    /// The official default for `SendFlight.skipsAnimation` (0x101e4984c):
    /// Reduce Motion, VoiceOver or Low Power Mode skip the whole flight.
    static func skipsAnimation(_ environment: Environment) -> Bool {
        environment.reduceMotion || environment.voiceOver || environment.lowPowerMode
    }

    /// The live system flags, injected in tests.
    static var currentEnvironment: Environment {
#if canImport(UIKit)
        Environment(reduceMotion: UIAccessibility.isReduceMotionEnabled,
                    voiceOver: UIAccessibility.isVoiceOverRunning,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
#else
        Environment(reduceMotion: false, voiceOver: false, lowPowerMode: false)
#endif
    }

    /// Starts a flight. `source` must be captured before the editor clears
    /// and the keyboard starts down.
    func begin(sessionID: String, pendingID: String, text: String, source: CGRect) {
        // One flight at a time: a second send lands the first immediately.
        land()
        let environment = environmentProvider()
        guard !text.isEmpty, !Self.skipsAnimation(environment),
              source.width > 0, source.height > 0 else {
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.skip",
                sessionID: sessionID,
                detail: ["pending": pendingID,
                         "empty": text.isEmpty ? "1" : "0",
                         "reduceMotion": environment.reduceMotion ? "1" : "0",
                         "voiceOver": environment.voiceOver ? "1" : "0",
                         "lowPower": environment.lowPowerMode ? "1" : "0"])
            return
        }
        flight = Flight(id: UUID(), sessionID: sessionID, pendingID: pendingID, text: text,
                        source: source, target: nil)
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.begin",
            sessionID: sessionID,
            detail: ["pending": pendingID,
                     "src": "\(Int(source.minX)),\(Int(source.minY)) \(Int(source.width))x\(Int(source.height))"])
        hiddenPendingID = pendingID
        // The row normally reports within a frame or two. The deadline keeps a
        // failed publication from leaving the row invisible forever.
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.land()
        }
    }

    /// The pending row's bubble reported its frame (window coordinates). The
    /// first report starts the spring; later reports follow the row while the
    /// send's bottom follow is still moving it.
    func bubbleFrameDidChange(pendingID: String, frame: CGRect) {
        guard var current = flight, current.pendingID == pendingID, !frame.isEmpty else {
            return
        }
        let firstTarget = current.target == nil
        guard current.target != frame else { return }
        current.target = frame
        flight = current
        if firstTarget {
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.target",
                sessionID: current.sessionID,
                detail: ["pending": current.pendingID,
                         "dst": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
                         "dx": String(Int(frame.minX - current.source.minX)),
                         "dy": String(Int(frame.minY - current.source.minY))])
        }
        // The row keeps moving while the send's bottom follow and the
        // keyboard dismissal run. Land only after the frame has been stable
        // for one spring window; a hard deadline above bounds the wait.
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(520))
            guard !Task.isCancelled else { return }
            self?.land()
        }
    }

    /// Ends the flight and reveals the real row. Called on arrival, on a
    /// failed send, on a hidden page, or when a second send starts.
    ///
    /// The row is revealed first and the copy leaves one frame later. Both
    /// draw at the same frame, so the overlap is invisible; removing the copy
    /// first could open a one-frame hole between the two view trees.
    func land() {
        settleTask?.cancel()
        settleTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        hiddenPendingID = nil
        guard let current = flight else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.land",
            sessionID: current.sessionID,
            detail: ["pending": current.pendingID,
                     "target": current.target == nil ? "0" : "1"],
            dedupe: false)
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard !Task.isCancelled else { return }
            // A new send may have replaced this flight in the meantime.
            if self?.flight?.id == current.id { self?.flight = nil }
        }
    }
}
