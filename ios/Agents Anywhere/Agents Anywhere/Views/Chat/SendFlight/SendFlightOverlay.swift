import Foundation
import SwiftUI

/// Draws a pending row while the flight hides it. Reading the controller in
/// `body` is what makes the row reappear the moment `land()` runs, without
/// waiting for another timeline apply.
struct SendFlightHiddenRow<Content: View>: View {
    let controller: SendFlightController
    let pendingID: String
    let content: Content
    /// The pop style's entrance: the row springs into place instead of the
    /// copy flying there. Starts once, when the row first appears.
    @State private var popShown = false

    init(controller: SendFlightController, pendingID: String,
         @ViewBuilder content: () -> Content) {
        self.controller = controller
        self.pendingID = pendingID
        self.content = content()
    }

    var body: some View {
        if let flight = controller.flight, flight.style == .popInList,
           flight.pendingID == pendingID {
            content
                .scaleEffect(popShown ? 1 : CGFloat(flight.tuning.popScale),
                             anchor: .bottomTrailing)
                .opacity(popShown ? 1 : 0)
                .offset(y: popShown ? 0 : CGFloat(flight.tuning.popOffset))
                .onAppear {
                    // Long enough that the part of the pop above the
                    // descending keyboard is still moving when the row
                    // emerges (~0.2 s after the tap).
                    withAnimation(.spring(response: flight.tuning.popResponse,
                                          dampingFraction: flight.tuning.popDamping)) {
                        popShown = true
                    }
                }
        } else {
            content.opacity(controller.hiddenPendingID == pendingID ? 0 : 1)
        }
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
            // The pop style lives in the row itself; only the flight draws a
            // copy here.
            if let flight = controller.flight, flight.style != .popInList {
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
    /// `flyIn`: the copy is visible from the send tap and rides the field
    /// down with the keyboard until its course is frozen. (`popInList` never
    /// draws this view.)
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
    /// The lab's course values, captured when the course is frozen. A
    /// mid-flight edit in the lab must not bend the running course.
    @State private var duration: Double = 0.36
    @State private var bounce: Double = 0.15
    @State private var controlX: Double = 0.85
    @State private var controlY: Double = 0.10

    init(flight: SendFlightController.Flight, containerOrigin: CGPoint) {
        self.flight = flight
        self.containerOrigin = containerOrigin
        let source = flight.source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        _current = State(initialValue: source)
        _visible = State(initialValue: flight.style == .flyIn)
    }

    var body: some View {
        Group {
            if let flightStart {
                // One analytic spring drives a frozen quadratic path. No
                // SwiftUI spring is retargeted while the row is still moving,
                // which is what made the copy circle.
                TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                    let progress = SendFlightCourse.spring(
                        context.date.timeIntervalSince(flightStart),
                        duration: duration, bounce: bounce)
                    let point = SendFlightCourse.bezier(
                        startPoint, controlPoint, endPoint, progress)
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
            if flight.style == .flyIn {
                withAnimation(.easeOut(duration: flight.tuning.fillDuration)) {
                    fillOpacity = 1
                }
            }
            handlePostSource()
            // The landing frame can arrive before this view mounts; onChange
            // only sees later changes.
            beginFlightIfReady()
        }
        .onChange(of: flight.currentSource) { _, source in
            guard flightStart == nil, flight.postSource == nil,
                  flight.style == .flyIn, let source else { return }
            current = source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        }
        .onChange(of: flight.postSource) { _, _ in handlePostSource() }
        .onChange(of: flight.launchTarget) { _, _ in beginFlightIfReady() }
        .onChange(of: flight.launchSource) { _, _ in beginFlightIfReady() }
    }

    /// The fallback path's start: the composer's post-keyboard rect. The
    /// normal path has already frozen its course from the layout final frame
    /// by the time this arrives, so this only moves the pre-launch `current`.
    private func handlePostSource() {
        guard let post = flight.postSource else { return }
        // Once a target is frozen the start is frozen with it; moving the
        // copy to the settled composer here made the flight launch from the
        // bottom (pp 2026-11-29: 有几次外飞有几次内飞).
        if flight.launchTarget == nil {
            current = post.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        }
        beginFlightIfReady()
    }

    /// Freezes the course once a landing frame is known, then flies one
    /// quadratic path. The frame arrives early when the adapter could read the
    /// row's final layout position (the normal path) and after the keyboard
    /// settles when it could not (a reading page). Later row reports are
    /// ignored: chasing them was the loop.
    private func beginFlightIfReady() {
        guard flightStart == nil, visible, let target = flight.launchTarget,
              let launchSource = flight.launchSource else { return }
        // The controller froze the start alongside the target: the composer's
        // live rect at the launch (or the `launchY` crossing). A post_source
        // that lands first must not move it.
        let start = launchSource.offsetBy(dx: -containerOrigin.x,
                                          dy: -containerOrigin.y)
        let end = target.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        startPoint = start.origin
        endPoint = end.origin
        // The copy keeps the final bubble's size for the whole flight: a
        // width interpolated from the composer's text width re-wrapped long
        // messages mid-flight, so the flying text did not match the landed
        // bubble (pp 2026-11-29: 有时候不是同一个样子).
        startSize = end.size
        endSize = end.size
        duration = flight.tuning.duration
        bounce = flight.tuning.bounce
        controlX = flight.tuning.controlX
        controlY = flight.tuning.controlY
        // The official path is horizontal-first: most of x early, little of y.
        controlPoint = CGPoint(
            x: start.minX + (end.minX - start.minX) * CGFloat(controlX),
            y: start.minY + (end.minY - start.minY) * CGFloat(controlY))
        current = start
        flightStart = Date()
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
