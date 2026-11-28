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
    /// The bubble's top-left, its size, and separate x/y springs: x leads,
    /// y starts 75 ms later, so a short hop bows toward the send key instead
    /// of running a straight diagonal (the official copy's measured path).
    @State private var x: CGFloat
    @State private var y: CGFloat
    @State private var width: CGFloat
    @State private var height: CGFloat
    /// `waitKeyboard`: the copy stays hidden until the keyboard settles.
    /// `rideKeyboard`: it is visible from the send tap and rides the field
    /// down with the keyboard.
    @State private var visible: Bool
    /// The upward flight only starts after the keyboard-settle phase.
    @State private var canFly = false

    init(flight: SendFlightController.Flight, containerOrigin: CGPoint) {
        self.flight = flight
        self.containerOrigin = containerOrigin
        let source = flight.source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        _x = State(initialValue: source.minX)
        _y = State(initialValue: source.minY)
        _width = State(initialValue: source.width)
        _height = State(initialValue: source.height)
        _visible = State(initialValue: flight.style == .rideKeyboard)
    }

    var body: some View {
        SendFlightBubble(text: flight.text, fillOpacity: fillOpacity)
            .frame(width: max(width, 1), height: max(height, 1),
                   alignment: .topTrailing)
            .position(x: x + width / 2, y: y + height / 2)
            .opacity(visible ? 1 : 0)
            .onAppear {
                if flight.style == .rideKeyboard {
                    withAnimation(.easeOut(duration: 0.1)) { fillOpacity = 1 }
                }
                if flight.postSource != nil { handlePostSource() }
            }
            .onChange(of: flight.currentSource) { _, source in
                guard flight.postSource == nil, flight.style == .rideKeyboard,
                      let source else { return }
                let local = source.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
                x = local.minX
                y = local.minY
                width = local.width
                height = local.height
            }
            .onChange(of: flight.postSource) { _, _ in handlePostSource() }
            .onChange(of: flight.target) { _, _ in
                if canFly { moveToTarget() }
            }
    }

    /// Both styles start their upward flight from the composer's post-keyboard
    /// rect. `ride` first animates the copy down with the keyboard (0.4 s,
    /// easeOut); `wait` keeps it hidden and pops it in at that rect.
    private func handlePostSource() {
        guard let post = flight.postSource else { return }
        let local = post.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        x = local.minX
        y = local.minY
        width = local.width
        height = local.height
        if flight.style == .waitKeyboard {
            visible = true
            withAnimation(.easeOut(duration: 0.1)) { fillOpacity = 1 }
        }
        canFly = true
        moveToTarget()
    }

    private func moveToTarget() {
        guard canFly, let target = flight.target else { return }
        let local = target.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        // Official `SendFlightCourse.travel`: Spring(0.36/0.15). x takes it
        // immediately; y lags 75 ms on a slightly longer spring, which is the
        // measured "horizontal first, then lift" path.
        withAnimation(.spring(duration: 0.36, bounce: 0.15)) {
            x = local.minX
            width = local.width
        }
        withAnimation(.spring(duration: 0.40, bounce: 0.15).delay(0.075)) {
            y = local.minY
            height = local.height
        }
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
