import SwiftUI

/// Floating Liquid Glass circle with a system icon — the pattern the Wiki
/// create flow already uses for its close button. The icon size is fixed so a
/// page-sheet control does not shrink with Dynamic Type.
struct GlassCircleIconButton: View {
    let systemName: String
    var diameter: CGFloat = 44
    var iconSize: CGFloat = 15
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .regular))
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: Circle())
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.38 : 0.07),
                    radius: colorScheme == .dark ? 14 : 10,
                    y: colorScheme == .dark ? 6 : 3)
        }
        .buttonStyle(.plain)
    }
}
