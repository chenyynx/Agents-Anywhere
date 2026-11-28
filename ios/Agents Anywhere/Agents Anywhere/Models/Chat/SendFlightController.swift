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
/// How the copy enters the list. Temporary A/B styles while the send flight
/// is tuned on device; the chat page's overflow menu selects them and the
/// enum goes away once pp picks one.
enum SendFlightMotionStyle: String, CaseIterable {
    /// The copy leaves the typed text at the send tap and flies one course to
    /// the pending bubble's final frame (the official shape, no keyboard
    /// wait).
    case flyIn
    /// No copy: the pending bubble springs into place inside the list while
    /// the keyboard drops.
    case popInList

    static let storageKey = "send.flight.motion"

    static var current: SendFlightMotionStyle {
        Self(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .flyIn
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
        /// The lab's values at send time; a mid-flight change never alters a
        /// course that is already frozen.
        let tuning: SendFlightTuning
        /// Window coordinates: the composer text's used rect, expanded by the
        /// bubble's padding. The copy's text starts exactly where the field's
        /// text started, so the hand-off has no jump.
        let source: CGRect
        /// Re-reads the composer text rect while the keyboard dismisses.
        let sourceProvider: (() -> CGRect?)?
        /// The composer text rect re-read on every tick while the keyboard
        /// dismisses; the copy rides it until its course is frozen.
        var currentSource: CGRect?
        /// The composer text rect after the keyboard settled. The fallback
        /// path starts from here; the normal path has already launched.
        var postSource: CGRect?
        /// Window coordinates reported by the pending row's bubble.
        var target: CGRect?
        /// The last live report, kept only to compare the predicted landing
        /// frame against where the row actually rested (`send.flight.land`).
        var lastLiveTarget: CGRect?
        /// The target frozen for the flight. Normally the layout-final frame
        /// the adapter reports at the first bubble frame (launch at the tap);
        /// on a reading page, the frame after it has been quiet for a few
        /// frames (the row keeps moving during the send's bottom follow, and
        /// launching at the first live frame landed ~30 pt short — log
        /// 2026-11-29: 634 vs final 603).
        var launchTarget: CGRect?
        /// The composer rect the copy occupied when the target was frozen.
        /// Captured here, not read by the view at launch time: `postSource`
        /// can land before the view processes `launchTarget`, and its settled
        /// rect then made some flights start from the bottom of the composer
        /// (upward, "内飞") instead of the typed text (downward, "外飞").
        var launchSource: CGRect?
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
    /// The lab's values; tests inject them instead of writing UserDefaults,
    /// so parallel suites cannot leak a tuned value into each other.
    @ObservationIgnored var tuningProvider: () -> SendFlightTuning = {
        SendFlightTuning.current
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
                        style: style, tuning: tuningProvider(),
                        source: source, sourceProvider: sourceProvider,
                        currentSource: source, postSource: nil, target: nil,
                        lastLiveTarget: nil, launchTarget: nil, launchSource: nil)
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.begin",
            sessionID: sessionID,
            detail: ["pending": pendingID, "style": style.rawValue,
                     "src": "\(Int(source.minX)),\(Int(source.minY)) \(Int(source.width))x\(Int(source.height))"])
        hiddenPendingID = pendingID
        if style == .popInList {
            // The pop lives in the row itself; the controller only times the
            // working row's reveal so it does not appear under a bubble that
            // is still springing in.
            scheduleSettleLanding()
        } else if let flightID = flight?.id {
            // The keyboard's hide is ~0.38 s. Follow the composer's text rect
            // while it moves; the copy rides it until the landing frame is
            // known (a reading page falls back to the keyboard-settled path).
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
                // `launchY`: start the ascent once the copy has ridden the
                // input box down to the requested Y (0 = launch immediately
                // when the landing frame arrived, handled in the report).
                if current.launchTarget != nil, current.launchSource == nil,
                   current.tuning.launchY > 0,
                   rect.minY >= current.tuning.launchY {
                    current.launchSource = rect
                    self.flight = current
                    self.scheduleSettleLanding()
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
            current.launchTarget = nil
        }
        // The copy has ridden the input box to rest. If a frozen target is
        // still waiting for its `launchY` threshold, start from here — the
        // keyboard never reached the requested Y.
        var startedHere = false
        if current.launchTarget != nil, current.launchSource == nil {
            current.launchSource = rect
            startedHere = true
        }
        flight = current
        ClientDiagnosticsLog.shared.record(
            kind: "send.flight.post_source",
            sessionID: current.sessionID,
            detail: ["pending": current.pendingID, "style": current.style.rawValue,
                     "rect": "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"])
        if startedHere {
            scheduleSettleLanding()
        } else if current.launchTarget == nil, current.target != nil {
            settleTargetAfterQuiet()
        }
    }

    /// The pending row's bubble reported its frame (window coordinates).
    /// `finalFrame` is where the adapter expects the bubble to rest once the
    /// send's bottom follow finishes; it launches the copy at the tap instead
    /// of waiting for the keyboard. A live frame (no `finalFrame`) follows the
    /// row while the follow is still moving it — the fallback path for a page
    /// that is not following the bottom.
    func bubbleFrameDidChange(pendingID: String, frame: CGRect,
                              finalFrame: CGRect? = nil) {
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
        current.lastLiveTarget = frame
        self.flight = current
        // The adapter read the row's final frame out of the layout: freeze the
        // course and launch at the tap. Waiting for the keyboard and for the
        // row's bottom follow was the ~0.36 s takeoff delay pp reported on
        // b1769 ("就是从输入框飞出去的时候").
        if let finalFrame, !finalFrame.isEmpty, current.style == .flyIn,
           current.launchTarget == nil {
            if Self.screenBounds?.intersects(finalFrame) ?? true {
                current.target = finalFrame
                current.launchTarget = finalFrame
                // 0 = launch now, from the composer's live rect (b1779). A
                // larger `launchY` lets the copy ride the keyboard deeper;
                // the ride tick freezes the start when it crosses.
                if current.tuning.launchY <= 0 {
                    current.launchSource = current.currentSource ?? current.source
                }
                self.flight = current
                ClientDiagnosticsLog.shared.record(
                    kind: "send.flight.target.final",
                    sessionID: current.sessionID,
                    detail: ["pending": current.pendingID,
                             "dst": "\(Int(finalFrame.minX)),\(Int(finalFrame.minY)) \(Int(finalFrame.width))x\(Int(finalFrame.height))",
                             "src": current.launchSource.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "-",
                             "live": "\(Int(frame.minX)),\(Int(frame.minY))",
                             "dy": String(Int(finalFrame.minY - frame.minY))])
                if current.launchSource != nil {
                    scheduleSettleLanding()
                }
                return
            }
            // A bad prediction must never eat the flight: fall through to the
            // live-frame path (the keyboard-settled fallback) instead.
            ClientDiagnosticsLog.shared.record(
                kind: "send.flight.target.final_rejected",
                sessionID: current.sessionID,
                detail: ["pending": current.pendingID,
                         "dst": "\(Int(finalFrame.minX)),\(Int(finalFrame.minY)) \(Int(finalFrame.width))x\(Int(finalFrame.height))",
                         "live": "\(Int(frame.minX)),\(Int(frame.minY))"])
        }
        // A frozen course ignores later live frames; they only feed the
        // landing diagnostic (the row keeps moving during its follow).
        guard current.launchTarget == nil else { return }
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
        self.flight = current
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
            current.launchSource = current.currentSource ?? current.source
            self.flight = current
            self.scheduleSettleLanding()
        }
    }

    /// Lands one spring window after the copy's course is frozen. The spring
    /// is the official 0.36 s; 440 ms leaves a frame of margin and still
    /// reveals the row before the reader notices the copy holding still. A
    /// hard deadline in `begin` bounds a row that never reports.
    private func scheduleSettleLanding() {
        settleTask?.cancel()
        let delay = flight?.tuning.landingDelay ?? SendFlightTuning().landingDelay
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self else { return }
            // The row must have arrived before its hidden copy is swapped for
            // it: revealing mid-follow would show the row at the intermediate
            // frame. A late follow gets up to 0.32 s more.
            for _ in 0..<8 {
                guard let flight = self.flight, let target = flight.launchTarget,
                      let live = flight.lastLiveTarget else { break }
                if abs(live.minY - target.minY) <= 2.5 { break }
                try? await Task.sleep(for: .milliseconds(40))
                if Task.isCancelled { return }
            }
            self.land()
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
                     "dst": current.target.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "-",
                     // Where the row was actually last seen: a predicted
                     // landing is only correct when this matches `dst`.
                     "live": current.lastLiveTarget.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "-"],
            dedupe: false)
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(24))
            guard !Task.isCancelled else { return }
            // A new send may have replaced this flight in the meantime.
            if self?.flight?.id == current.id { self?.flight = nil }
        }
    }
}
