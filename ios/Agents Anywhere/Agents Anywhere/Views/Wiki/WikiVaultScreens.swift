import SwiftUI

// MARK: - Vault list

/// 管理页：库是「文件夹」，用平面行而不是设置卡片；当前库一个陶土点标出。
/// 新建/了解放到底部，沿用创建流的黑胶囊 + 蓝下划线链接。
struct WikiVaultListScreen: View {
    let model: WikiModel
    var onCreate: () -> Void
    var onLearn: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if model.vaults.isEmpty {
                    Text("还没有库")
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .padding(.vertical, 24)
                } else {
                    vaults
                }

                actions
                    .padding(.top, 30)
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(String(localized: "Wiki Vaults"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var vaults: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.vaults.enumerated()), id: \.element.id) { index, vault in
                vaultRow(vault)
                if index < model.vaults.count - 1 {
                    Rectangle()
                        .fill(WikiStyle.hairline(scheme))
                        .frame(height: 0.5)
                }
            }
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
                    Image(systemName: "folder")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WikiStyle.text300(scheme).opacity(0.8))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(vault.name)
                            .font(WikiStyle.font(17))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                        Text(vault.root)
                            .font(WikiStyle.mono(11))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    if model.current?.id == vault.id {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(WikiStyle.accent)
                                .frame(width: 5, height: 5)
                            Text("当前")
                                .font(WikiStyle.font(11, weight: .medium))
                                .foregroundStyle(WikiStyle.accent)
                        }
                    }
                }
                .padding(.vertical, 13)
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
    }

    private var actions: some View {
        VStack(spacing: 10) {
            WikiPrimaryButton(title: "新建 Wiki 库", action: onCreate)
            WikiLearnLink(action: onLearn)
        }
    }
}
