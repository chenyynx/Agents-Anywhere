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
/// How the copy handles the keyboard's dismissal. Temporary A/B styles while
/// the send flight is tuned on device; the chat page's overflow menu selects
/// them and the enum goes away once pp picks one.
enum SendFlightMotionStyle: String, CaseIterable {
    /// The copy rides the composer down with the keyboard, then flies up.
    case rideKeyboard
    /// The copy stays hidden until the keyboard settles, then flies up.
    case waitKeyboard

    static let storageKey = "send.flight.motion"

    static var current: SendFlightMotionStyle {
        Self(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .rideKeyboard
    }
}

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
        let style: SendFlightMotionStyle
        /// Window coordinates: the composer text's used rect, expanded by the
        /// bubble's padding. The copy's text starts exactly where the field's
        /// text started, so the hand-off has no jump.
        let source: CGRect
        /// Re-reads the composer text rect while the keyboard dismisses.
        let sourceProvider: (() -> CGRect?)?
        /// The composer text rect re-read on every tick while the keyboard
        /// dismisses. `rideKeyboard` draws the copy here; `waitKeyboard`
        /// stays hidden.
        var currentSource: CGRect?
        /// The composer text rect after the keyboard settled; the flight
        /// starts from here.
        var postSource: CGRect?
        /// Window coordinates reported by the pending row's bubble.
        var target: CGRect?
        /// The target frozen for the flight, once the row's frame has been
        /// quiet for a few frames. The row keeps moving up during the send's
        /// bottom follow; launching at the first valid frame landed ~30 pt
        /// short (log 2026-11-29: 634 vs final 603).
        var launchTarget: CGRect?
    }

    private(set) var flight: Flight?
    /// The pending row hidden while `flight` is airborne.
    private(set) var hiddenPendingID: String?
    /// Two waits guard the landing: one debounces on the row's reported
    /// frame (the keyboard's dismissal keeps moving it), the other is a hard
    /// deadline for a row that never reports.
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var targetSettleTask: Task<Void, Never>?
    /// The live flags; tests inject them instead of touching the system.
    @ObservationIgnored var environmentProvider: () -> Environment = {
        SendFlightController.currentEnvironment
    }

    /// The official default for `SendFlight.skipsAnimation` (0x101e4984c):
    /// Reduce Motion, VoiceOver or Low Power Mode skip the whole flight.
    static func skipsAnimation(_ environment: Environment) -> Bool {
        environment.reduceMotion || environment.voiceOver || environment.lowPowerMode
    }

    /// The screen box, used to drop a row frame reported from below the
    /// viewport (the pending row can report before the send follow scrolls it
    /// in; flying there first made the copy dive off-screen and return).
    static var screenBounds: CGRect? {
#if canImport(UIKit)
        UIScreen.main.bounds
#else
        nil
#endif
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
    func begin(sessionID: String, pendingID: String, text: String, source: CGRect,
               style: SendFlightMotionStyle = .current,
               sourceProvider: (() -> CGRect?)? = nil) {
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
                        style: style, source: source, sourceProvider: sourceProvider,
                        currentSource: source, postSource: nil, target: nil,
                        launchTarget: nil)
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.begin",
            sessionID: sessionID,
            detail: ["pending": pendingID, "style": style.rawValue,
                     "src": "\(Int(source.minX)),\(Int(source.minY)) \(Int(source.width))x\(Int(source.height))"])
        hiddenPendingID = pendingID
        // The keyboard's hide is ~0.38 s. Follow the composer's text rect
        // while it moves; both styles start their upward flight at the rect
        // it rests on.
        if let flightID = flight?.id {
            trackKeyboardRide(flightID: flightID)
        }
        // The row normally reports within a frame or two. The deadline keeps a
        // failed publication from leaving the row invisible forever.
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1900))
            guard !Task.isCancelled else { return }
            self?.land()
        }
    }

    /// Follows the composer's text rect at ~60 Hz while the keyboard
    /// dismisses. Three unchanged ticks (≈50 ms) mark the resting rect; a
    /// 0.65 s cap covers a provider that never settles.
    private func trackKeyboardRide(flightID: UUID) {
        Task { [weak self] in
            var last: CGRect?
            var stableTicks = 0
            var ticks = 0
            // Do not settle on the untouched source before the keyboard
            // actually starts moving the composer.
            var sawMovement = false
            while !Task.isCancelled {
                guard let self, var current = self.flight,
                      current.id == flightID, current.postSource == nil else { return }
                let rect = current.sourceProvider?() ?? current.source
                if current.currentSource != rect {
                    current.currentSource = rect
                    self.flight = current
                }
                if let last,
                   abs(last.minX - rect.minX) < 0.5, abs(last.minY - rect.minY) < 0.5,
                   abs(last.width - rect.width) < 0.5, abs(last.height - rect.height) < 0.5 {
                    stableTicks += 1
                } else {
                    stableTicks = 0
                }
                if abs(rect.minY - current.source.minY) > 1
                    || abs(rect.minX - current.source.minX) > 1 {
                    sawMovement = true
                }
                last = rect
                ticks += 1
                // ~0.65 s cap at 16 ms per tick.
                if (sawMovement && stableTicks >= 3) || ticks >= 42 {
                    self.finishKeyboardRide(flightID: flightID, rect: rect)
                    return
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Marks the resting rect and lets the copy start its upward flight.
    private func finishKeyboardRide(flightID: UUID, rect: CGRect) {
        guard var current = flight, current.id == flightID, current.postSource == nil else {
            return
        }
        current.postSource = rect
        // A pre-keyboard target can still sit at/below the composer (log
        // 2026-11-29: y=836 before the list scrolled to 603). Flying there
        // first made the copy dive; drop it and wait for the post-keyboard
        // frame instead.
        if let target = current.target, target.maxY > rect.minY + 12 {
            current.target = nil
        }
        flight = current
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.post_source",
            sessionID: current.sessionID,
            detail: ["pending": current.pendingID, "style": current.style.rawValue,
                     "rect": "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"])
        if current.target != nil {
            settleTargetAfterQuiet()
        }
    }

    /// The pending row's bubble reported its frame (window coordinates). The
    /// first report starts the spring; later reports follow the row while the
    /// send's bottom follow is still moving it.
    func bubbleFrameDidChange(pendingID: String, frame: CGRect) {
        guard var current = flight, current.pendingID == pendingID, !frame.isEmpty else {
            return
        }
        if let bounds = Self.screenBounds, !bounds.intersects(frame) {
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.target.offscreen",
                sessionID: current.sessionID,
                detail: ["pending": current.pendingID,
                         "dst": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
                         "screen": "\(Int(bounds.width))x\(Int(bounds.height))"])
            return
        }
        // The pending bubble must rest above the composer's text line. A row
        // still below it is mid-scroll; accepting it sends the copy into the
        // composer and back.
        if let post = current.postSource, frame.maxY > post.minY + 12 {
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.target.below_composer",
                sessionID: current.sessionID,
                detail: ["pending": current.pendingID,
                         "dst": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
                         "post": "\(Int(post.minX)),\(Int(post.minY)) \(Int(post.width))x\(Int(post.height))"])
            return
        }
        let firstTarget = current.target == nil
        guard current.target != frame else { return }
        current.target = frame
        flight = current
        if current.postSource != nil {
            settleTargetAfterQuiet()
        }
        if firstTarget {
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.target",
                sessionID: current.sessionID,
                detail: ["pending": current.pendingID,
                         "dst": "\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))",
                         "dx": String(Int(frame.minX - current.source.minX)),
                         "dy": String(Int(frame.minY - current.source.minY))])
        }
    }

    /// Freezes the launch target only after the row's frame has been quiet for
    /// ~70 ms. The send follow moves the pending row ~30 pt after its first
    /// valid frame; flying to that intermediate frame left a visible snap at
    /// landing.
    private func settleTargetAfterQuiet() {
        targetSettleTask?.cancel()
        targetSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled, let self, var current = self.flight,
                  current.launchTarget == nil, let target = current.target else { return }
            current.launchTarget = target
            self.flight = current
            self.scheduleSettleLanding()
        }
    }

    /// Lands one spring window after the copy's last input (the target row's
    /// frame, after the keyboard has settled). A hard deadline in `begin`
    /// bounds a row that never reports.
    private func scheduleSettleLanding() {
        settleTask?.cancel()
        // Both styles start the upward springs at `postSource`; the x spring
        // settles in ~0.45 s and the delayed y spring in ~0.58 s. 650 ms
        // covers both; the keyboard-ride time happened before this, so adding
        // it again held the landed copy still for ~0.5 s (pp 2026-11-29).
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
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
                     "target": current.target == nil ? "0" : "1",
                     "dst": current.target.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-"],
            dedupe: false)
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard !Task.isCancelled else { return }
            // A new send may have replaced this flight in the meantime.
            if self?.flight?.id == current.id { self?.flight = nil }
        }
    }
}
