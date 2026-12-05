import SwiftUI

/// One Liquid Glass capsule carrying two actions (the official code reader's
/// copy/overflow control). Callers supply each action's button, including its
/// frame and accessibility label.
struct GlassActionCapsule<Leading: View, Trailing: View>: View {
    let width: CGFloat
    let height: CGFloat
    let leading: Leading
    let trailing: Trailing

    @Environment(\.colorScheme) private var colorScheme

    init(
        width: CGFloat = 99,
        height: CGFloat = 44,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.width = width
        self.height = height
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 0) {
            leading
            trailing
        }
        .frame(width: width, height: height)
        .glassEffect(.regular.interactive(), in: Capsule())
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.38 : 0.07),
            radius: colorScheme == .dark ? 14 : 10,
            y: colorScheme == .dark ? 6 : 3)
    }
}
