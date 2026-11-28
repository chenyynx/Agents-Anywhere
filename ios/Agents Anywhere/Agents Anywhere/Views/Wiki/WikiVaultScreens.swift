import SwiftUI

// MARK: - Vault list

/// 管理页：一张「Wiki 库」白卡 + 一张操作卡。切换库是低频动作，页面保持安静。
struct WikiVaultListScreen: View {
    let model: WikiModel
    var onCreate: () -> Void
    var onLearn: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                vaultSection
                actionSection
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(String(localized: "Wiki Vaults"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var vaultSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Wiki Vaults"))
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.header(scheme))
                .padding(.leading, 4)

            VStack(spacing: 0) {
                if model.vaults.isEmpty {
                    Text(String(localized: "No vaults yet"))
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .padding(.horizontal, WikiStyle.inset)
                        .frame(minHeight: 56, alignment: .leading)
                } else {
                    ForEach(Array(model.vaults.enumerated()), id: \.element.id) { index, vault in
                        vaultRow(vault)
                        if index < model.vaults.count - 1 {
                            divider
                        }
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .fill(WikiStyle.card(scheme))
                    .shadow(color: AppTheme.controlShadow(scheme), radius: 10, x: 0, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            )
        }
    }

    private func vaultRow(_ vault: WikiVault) -> some View {
        HStack(spacing: 8) {
            Button {
                Task {
                    await model.open(vault)
                    dismiss()
                }
            } label: {
                HStack(spacing: 12) {
                    WikiIconTile(tone: vaultTone(vault), size: 32)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(vault.name)
                            .font(WikiStyle.font(17))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                        Text("\(vault.root) · \(templateLabel(vault))")
                            .font(WikiStyle.font(13))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if model.current?.id == vault.id {
                        Text("当前")
                            .font(WikiStyle.font(11, weight: .medium))
                            .foregroundStyle(WikiStyle.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(WikiStyle.accentSoft(scheme)))
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(WikiPressStyle())

            Menu {
                Button(role: .destructive) {
                    model.removeVault(vault)
                } label: {
                    Label(String(localized: "Remove"), systemImage: "minus.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(String(localized: "Vault actions"))
        }
        .padding(.leading, WikiStyle.inset)
        .padding(.trailing, 4)
        .frame(minHeight: 56)
    }

    private var actionSection: some View {
        VStack(spacing: 0) {
            actionRow(
                title: String(localized: "New Wiki Vault"),
                systemImage: "plus",
                action: onCreate
            )
            divider
            actionRow(
                title: String(localized: "Learn About Wiki"),
                systemImage: "questionmark.circle",
                action: onLearn
            )
        }
        .background(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .shadow(color: AppTheme.controlShadow(scheme), radius: 10, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
        )
    }

    private func actionRow(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        let tone = WikiFolderTone(
            icon: systemImage,
            color: systemImage == "plus" ? WikiStyle.accent : WikiStyle.blue(scheme),
            soft: systemImage == "plus" ? WikiStyle.accentSoft(scheme) : WikiStyle.blueSoft(scheme)
        )
        return Button(action: action) {
            HStack(spacing: 12) {
                WikiIconTile(tone: tone, size: 28)
                Text(title)
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.5))
            }
            .padding(.horizontal, WikiStyle.inset)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
    }

    private var divider: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(height: 0.5)
            .padding(.leading, WikiStyle.inset)
    }

    private func vaultTone(_ vault: WikiVault) -> WikiFolderTone {
        let current = model.current?.id == vault.id
        return WikiFolderTone(
            icon: "book.closed",
            color: current ? WikiStyle.accent : WikiStyle.blue(scheme),
            soft: current ? WikiStyle.accentSoft(scheme) : WikiStyle.blueSoft(scheme)
        )
    }

    private func templateLabel(_ vault: WikiVault) -> String {
        WikiTemplate(rawValue: vault.template)?.structure ?? vault.template
    }
}
