import SwiftUI

/// One row of the checkable overflow menu.
struct CheckableGlassMenuItem: Identifiable {
    let id = UUID()
    let title: String
    let isOn: Bool
    let action: () -> Void

    init(title: String, isOn: Bool, action: @escaping () -> Void) {
        self.title = title
        self.isOn = isOn
        self.action = action
    }
}

/// The official iOS 26 checkable overflow menu: one Liquid Glass panel,
/// 36 pt rows and the system checkmark. The caller positions the panel and
/// supplies dismissal in each row's action.
struct CheckableGlassMenu: View {
    let items: [CheckableGlassMenuItem]
    var width: CGFloat = 248

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                Button(action: item.action) {
                    HStack(spacing: 13) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .regular))
                            .frame(width: 10, height: 10)
                            .opacity(item.isOn ? 1 : 0)
                            .accessibilityHidden(true)
                        Text(item.title)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityValue(item.isOn
                    ? String(localized: "已开启")
                    : String(localized: "已关闭"))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(width: width, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 40, style: .continuous))
        .shadow(
            color: .black.opacity(colorScheme == .dark ? 0.5 : 0.16),
            radius: 24,
            y: 10)
        .contentShape(RoundedRectangle(cornerRadius: 40, style: .continuous))
    }
}
