import SwiftUI

// MARK: - Vault list

/// Management page reached from the note list's menu. Switching vaults is rare,
/// so this page stays a plain list and never blocks the daily path.
struct WikiVaultListScreen: View {
    let model: WikiModel
    var onCreate: () -> Void
    var onLearn: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        List {
            Section(String(localized: "Wiki Vaults")) {
                if model.vaults.isEmpty {
                    Text(String(localized: "No vaults yet"))
                        .font(SettingsStyle.text(15))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                } else {
                    ForEach(model.vaults) { vault in
                        Button {
                            Task {
                                await model.open(vault)
                                dismiss()
                            }
                        } label: {
                            row(vault)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                model.removeVault(vault)
                            } label: {
                                Label(String(localized: "Remove"), systemImage: "minus.circle")
                            }
                        }
                    }
                }
            }

            Section {
                Button(action: onCreate) {
                    Label(String(localized: "New Wiki Vault"), systemImage: "plus")
                }
                Button(action: onLearn) {
                    Label(String(localized: "Learn About Wiki"), systemImage: "questionmark.circle")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: CodePageTheme.pageBackgroundUIColor).ignoresSafeArea())
        .navigationTitle(String(localized: "Wiki Vaults"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ vault: WikiVault) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(vault.name)
                    .font(SettingsStyle.text(15))
                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                Text("\(vault.root) · \(templateLabel(vault))")
                    .font(SettingsStyle.text(13))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.current?.id == vault.id {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
            }
        }
        .frame(minHeight: SettingsStyle.rowMinHeight, alignment: .leading)
        .contentShape(.rect)
    }

    private func templateLabel(_ vault: WikiVault) -> String {
        WikiTemplate(rawValue: vault.template)?.structure ?? vault.template
    }
}
