import Foundation
import SwiftUI

/// Draws a pending row while the flight hides it. Reading the controller in
/// `body` is what makes the row reappear the moment `land()` runs, without
/// waiting for another timeline apply.
struct SendFlightHiddenRow<Content: View>: View {
    let controller: SendFlightController
    let pendingID: String
    let content: Content

    init(controller: SendFlightController, pendingID: String,
         @ViewBuilder content: () -> Content) {
        self.controller = controller
        self.pendingID = pendingID
        self.content = content()
    }

    var body: some View {
        content.opacity(controller.hiddenPendingID == pendingID ? 0 : 1)
    }
}

/// Hides the working row while the copy is airborne: the row is the send's
/// progress signal after the bubble lands, not a gap filler under a flying
/// bubble (the official stage hides its rows until the copy arrives).
struct SendFlightWorkingHidden<Content: View>: View {
    let controller: SendFlightController
    let content: Content

    init(controller: SendFlightController, @ViewBuilder content: () -> Content) {
        self.controller = controller
        self.content = content()
    }

    var body: some View {
        content.opacity(controller.flight == nil ? 1 : 0)
    }
}

/// The airborne copy above the page. `SendFlightController` stores rectangles
/// in UIKit window coordinates (the composer's text view and the timeline
/// row report there); the overlay converts them with its own global origin,
/// which is why it does not need a page-relative coordinate space name.
struct SendFlightOverlay: View {
    let controller: SendFlightController

    var body: some View {
        GeometryReader { proxy in
            if let flight = controller.flight {
                SendFlightAirborneBubble(flight: flight,
                                         containerOrigin: proxy.frame(in: .global).origin)
                    .id(flight.id)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct SendFlightAirborneBubble: View {
    let flight: SendFlightController.Flight
    let containerOrigin: CGPoint

    /// The bubble's fill is transparent at takeoff: the composer's text is
    /// already where the copy's text is, so only the background fades in
    /// (official fill, 0.1 s easeOut).
    @State private var fillOpacity: Double = 0
    /// `waitKeyboard`: the copy stays hidden until the keyboard settles.
    /// `rideKeyboard`: it is visible from the send tap and rides the field
    /// down with the keyboard.
    @State private var visible: Bool
    /// The rect the copy occupies before the upward flight (the ride ticks
    /// update it; a wait copy starts here).
    @State private var current: CGRect
    /// Once set, the copy follows one fixed path. `nil` = still riding or
    /// waiting. The path is frozen on purpose: retargeting two springs at a
    /// moving row produced a visible loop (pp 2026-11-29: 气泡在绕圈).
    @State private var flightStart: Date?
    @State private var startPoint: CGPoint = .zero
    @State private var controlPoint: CGPoint = .zero
    @State private var endPoint: CGPoint = .zero
    @State private var startSize: CGSize = .zero
    @State private var endSize: CGSize = .zero

    init(flight: SendFlightController.Flight, containerOrigin: CGPoint) {
        self.flight = flight
        self.containerOrigin = containerOrigin
        let source = flight.source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        _current = State(initialValue: source)
        _visible = State(initialValue: flight.style == .rideKeyboard)
    }

    var body: some View {
        Group {
            if let flightStart {
                // One analytic spring drives a frozen quadratic path. No
                // SwiftUI spring is retargeted while the row is still moving,
                // which is what made the copy circle.
                TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                    let progress = Self.spring(
                        context.date.timeIntervalSince(flightStart),
                        duration: 0.36, bounce: 0.15)
                    let point = Self.bezier(startPoint, controlPoint, endPoint, progress)
                    let width = endSize.width
                    let height = endSize.height
                    SendFlightBubble(text: flight.text, fillOpacity: fillOpacity)
                        .frame(width: max(width, 1), height: max(height, 1),
                               alignment: .topTrailing)
                        .position(x: point.x + width / 2, y: point.y + height / 2)
                }
            } else {
                SendFlightBubble(text: flight.text, fillOpacity: fillOpacity)
                    .frame(width: max(current.width, 1), height: max(current.height, 1),
                           alignment: .topTrailing)
                    .position(x: current.midX, y: current.midY)
                    .opacity(visible ? 1 : 0)
            }
        }
        .onAppear {
            if flight.style == .rideKeyboard {
                withAnimation(.easeOut(duration: 0.1)) { fillOpacity = 1 }
            }
            handlePostSource()
        }
        .onChange(of: flight.currentSource) { _, source in
            guard flightStart == nil, flight.postSource == nil,
                  flight.style == .rideKeyboard, let source else { return }
            current = source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        }
        .onChange(of: flight.postSource) { _, _ in handlePostSource() }
        .onChange(of: flight.launchTarget) { _, _ in beginFlightIfReady() }
    }

    /// Both styles start their upward flight at the composer's post-keyboard
    /// rect. `ride` has already carried the copy there; `wait` pops it in.
    private func handlePostSource() {
        guard let post = flight.postSource else { return }
        let local = post.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        current = local
        if flight.style == .waitKeyboard, flightStart == nil {
            visible = true
            withAnimation(.easeOut(duration: 0.1)) { fillOpacity = 1 }
        }
        beginFlightIfReady()
    }

    /// Freezes the target once the keyboard has settled and a valid frame is
    /// known, then flies one quadratic path. Later row reports are ignored:
    /// chasing them was the loop.
    private func beginFlightIfReady() {
        guard flightStart == nil, visible,
              let post = flight.postSource, let target = flight.launchTarget else { return }
        let start = post.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        let end = target.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        startPoint = start.origin
        endPoint = end.origin
        // The copy keeps the final bubble's size for the whole flight: a
        // width interpolated from the composer's text width re-wrapped long
        // messages mid-flight, so the flying text did not match the landed
        // bubble (pp 2026-11-29: 有时候不是同一个样子).
        startSize = end.size
        endSize = end.size
        // The official path is horizontal-first: most of x early, little of y.
        controlPoint = CGPoint(
            x: start.minX + (end.minX - start.minX) * 0.85,
            y: start.minY + (end.minY - start.minY) * 0.10)
        current = start
        flightStart = Date()
    }

    /// Underdamped closed-form spring, the same duration/bounce the official
    /// `SendFlightCourse.travel` uses (ω = 2π/duration, ζ = 1 − bounce).
    private static func spring(_ time: TimeInterval, duration: Double,
                               bounce: Double) -> CGFloat {
        guard time > 0 else { return 0 }
        let omega = 2 * Double.pi / duration
        let zeta = max(0.01, 1 - bounce)
        if zeta >= 1 {
            return CGFloat(1 - exp(-omega * time) * (1 + omega * time))
        }
        let damped = omega * sqrt(1 - zeta * zeta)
        let value = 1 - exp(-zeta * omega * time)
            * (cos(damped * time) + (zeta * omega / damped) * sin(damped * time))
        return CGFloat(min(1.02, value))
    }

    private static func bezier(_ start: CGPoint, _ control: CGPoint,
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

/// The copy is the bubble part of `CodeUserBubble`, without the row's leading
/// gutter: the flight moves the bubble itself, and its text width comes from
/// the same UIKit text view the real row uses.
private struct SendFlightBubble: View {
    let text: String
    let fillOpacity: Double
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        CodeUserBubbleText(
            text: text,
            color: CodePageTheme.userBubbleText.resolved(for: colorScheme))
            .padding(.horizontal, CodePageTheme.userBubbleHorizontalPadding)
            .padding(.vertical, CodePageTheme.userBubbleVerticalPadding)
            .background {
                RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                                 style: .continuous)
                    .fill(CodePageTheme.userBubbleFill.resolved(for: colorScheme))
                    .opacity(fillOpacity)
            }
    }
}
