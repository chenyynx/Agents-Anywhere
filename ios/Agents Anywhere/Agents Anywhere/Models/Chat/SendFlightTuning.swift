import CoreGraphics
import Foundation

/// Runtime-tunable parameters for the send flight. The hidden animation lab
/// (`/1013` in the composer) edits these on device; every default is the
/// shipped constant, so an install that never opens the lab behaves exactly
/// like the hardcoded version. Values are clamped on read and save: a stale
/// or hand-edited value must never make the animation degenerate.
struct SendFlightTuning: Codable, Equatable {
    /// Spring duration in seconds. Shipped 0.30 after device tuning
    /// 2026-11-29 (the official 0.36 read too slow on the short distance).
    var duration: Double = 0.30
    /// Spring bounce (the official 0.15).
    var bounce: Double = 0.15
    /// Quadratic control point, as a fraction of the horizontal distance.
    /// Shipped 1.00: slide sideways first, then lift (pp 2026-11-29).
    var controlX: Double = 1.00
    /// Quadratic control point, as a fraction of the vertical distance.
    var controlY: Double = 0.10
    /// How long the copy's fill fades in (the official 0.1 s).
    var fillDuration: Double = 0.10
    /// Composer text Y where the ascent starts. 0 = start as soon as the
    /// landing frame is known (the b1779 behaviour); a larger value lets the
    /// copy ride the input box deeper before it lifts.
    var launchY: Double = 0
    /// Seconds from the frozen course to the row reveal (duration + margin).
    var landingDelay: Double = 0.40
    /// The pop style's spring (response/damping) and entrance transform.
    var popResponse: Double = 0.45
    var popDamping: Double = 0.72
    var popScale: Double = 0.80
    var popOffset: Double = 16

    static let storageKey = "send.flight.tuning"

    enum Limits {
        static let duration: ClosedRange<Double> = 0.18...0.80
        static let bounce: ClosedRange<Double> = 0...0.50
        static let control: ClosedRange<Double> = 0...1
        static let fill: ClosedRange<Double> = 0...0.40
        static let launchY: ClosedRange<Double> = 0...820
        static let landing: ClosedRange<Double> = 0.20...1.00
        static let popResponse: ClosedRange<Double> = 0.15...0.80
        static let popDamping: ClosedRange<Double> = 0.30...1.00
        static let popScale: ClosedRange<Double> = 0.50...1.00
        static let popOffset: ClosedRange<Double> = 0...40
    }

    static var current: SendFlightTuning {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(SendFlightTuning.self, from: data)
        else { return SendFlightTuning() }
        return decoded.clamped
    }

    var clamped: SendFlightTuning {
        var value = self
        value.duration = clamp(duration, Limits.duration, 0.30)
        value.bounce = clamp(bounce, Limits.bounce, 0.15)
        value.controlX = clamp(controlX, Limits.control, 1.00)
        value.controlY = clamp(controlY, Limits.control, 0.10)
        value.fillDuration = clamp(fillDuration, Limits.fill, 0.10)
        value.launchY = clamp(launchY, Limits.launchY, 0)
        value.landingDelay = clamp(landingDelay, Limits.landing, 0.40)
        value.popResponse = clamp(popResponse, Limits.popResponse, 0.45)
        value.popDamping = clamp(popDamping, Limits.popDamping, 0.72)
        value.popScale = clamp(popScale, Limits.popScale, 0.80)
        value.popOffset = clamp(popOffset, Limits.popOffset, 16)
        return value
    }

    func save() {
        guard let data = try? JSONEncoder().encode(clamped) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    /// One line for the lab's copy button, so a tuned set can be pasted back
    /// into the code defaults.
    var summary: String {
        func f(_ value: Double) -> String { String(format: "%.2f", value) }
        return "duration=\(f(duration)) bounce=\(f(bounce))"
            + " controlX=\(f(controlX)) controlY=\(f(controlY))"
            + " fill=\(f(fillDuration)) launchY=\(Int(launchY))"
            + " landing=\(f(landingDelay))"
            + " popResponse=\(f(popResponse)) popDamping=\(f(popDamping))"
            + " popScale=\(f(popScale)) popOffset=\(Int(popOffset))"
    }

    private func clamp(_ value: Double, _ range: ClosedRange<Double>,
                       _ fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// The composer command that opens the hidden animation lab. It is consumed
/// by the composer instead of being sent to the agent.
enum AnimationLabCommand {
    static let trigger = "/1013"

    static func matches(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == trigger
    }
}

/// The analytic spring and quadratic path shared by the production flight and
/// the lab's preview, so what the lab shows is what a send plays.
enum SendFlightCourse {
    /// Underdamped closed-form spring (ω = 2π/duration, ζ = 1 − bounce), the
    /// same shape the official `SendFlightCourse.travel` uses.
    static func spring(_ time: TimeInterval, duration: Double,
                       bounce: Double) -> CGFloat {
        guard time > 0 else { return 0 }
        let omega = 2 * Double.pi / max(0.01, duration)
        let zeta = max(0.01, 1 - bounce)
        if zeta >= 1 {
            return CGFloat(1 - exp(-omega * time) * (1 + omega * time))
        }
        let damped = omega * sqrt(1 - zeta * zeta)
        let value = 1 - exp(-zeta * omega * time)
            * (cos(damped * time) + (zeta * omega / damped) * sin(damped * time))
        return CGFloat(min(1.02, value))
    }

    static func bezier(_ start: CGPoint, _ control: CGPoint,
                       _ end: CGPoint, _ t: CGFloat) -> CGPoint {
        let oneMinus = 1 - t
        let x = oneMinus * oneMinus * start.x
            + 2 * oneMinus * t * control.x
            + t * t * end.x
        let y = oneMinus * oneMinus * start.y
            + 2 * oneMinus * t * control.y
            + t * t * end.y
        return CGPoint(x: x, y: y)
    }
}
