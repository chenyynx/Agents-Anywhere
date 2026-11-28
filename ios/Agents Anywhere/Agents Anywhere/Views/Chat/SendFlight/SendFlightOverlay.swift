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
    @State private var rect: CGRect

    init(flight: SendFlightController.Flight, containerOrigin: CGPoint) {
        self.flight = flight
        self.containerOrigin = containerOrigin
        _rect = State(initialValue: flight.source.offsetBy(dx: -containerOrigin.x,
                                                          dy: -containerOrigin.y))
    }

    var body: some View {
        SendFlightBubble(text: flight.text, fillOpacity: fillOpacity)
            .frame(width: max(rect.width, 1), height: max(rect.height, 1),
                   alignment: .topTrailing)
            .position(x: rect.midX, y: rect.midY)
            .onAppear {
                withAnimation(.easeOut(duration: 0.1)) { fillOpacity = 1 }
                moveToTarget()
            }
            .onChange(of: flight.target) { _, _ in moveToTarget() }
    }

    private func moveToTarget() {
        guard let target = flight.target else { return }
        let local = target.offsetBy(dx: -containerOrigin.x, dy: -containerOrigin.y)
        guard local != rect else { return }
        // Official `SendFlightCourse.travel`: Spring(duration: 0.36, bounce:
        // 0.15). The pending row reports its frame after layout, so the copy
        // starts moving on the report rather than on the send tap; the fill
        // fade covers the one-frame gap.
        withAnimation(.spring(duration: 0.36, bounce: 0.15)) {
            rect = local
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
