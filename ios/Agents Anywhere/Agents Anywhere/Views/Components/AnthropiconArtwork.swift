import SwiftUI

/// Fixed-size official Anthropicon artwork.
///
/// Use this instead of `AppSymbol` when the reference pins the artwork to a
/// fixed optical size. `AppSymbol` carries `@ScaledMetric` (it shrinks with
/// Dynamic Type) and silently falls back to `aa-CircleHelp` for an
/// unregistered name.
struct AnthropiconArtwork: View {
    let name: String
    let side: CGFloat

    init(_ name: String, side: CGFloat) {
        self.name = name
        self.side = side
    }

    var body: some View {
        Image(name)
            .resizable()
            .scaledToFit()
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}
