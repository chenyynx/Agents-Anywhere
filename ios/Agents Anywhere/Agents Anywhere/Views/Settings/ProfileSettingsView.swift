import SwiftUI

/// 个人资料: one page for who the account is, laid out after the official
/// page (IMG_0191, 2026-12-06): the avatar centred over an 「编辑照片」
/// capsule, then the name edited in place and saved with the toolbar check.
/// Email (verification code) and password (typed twice) keep their own
/// pages, pushed from rows on the same card stack.
struct ProfileSettingsView: View {
    @Binding var drafts: AccountSettingsDrafts
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var notice: RoutedNotice?
    @FocusState private var nicknameFocused: Bool

    /// IMG_0191: avatar 230 px ⇒ 96 pt, 「编辑照片」 capsule 182×67 px
    /// ⇒ 76×28 pt, 14 pt under the avatar (33 px).
    private let avatarSize: CGFloat = 96
    private let capsuleHeight: CGFloat = 28
    private let capsuleGap: CGFloat = 14

    private var nickname: String {
        drafts.nickname.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var canSave: Bool {
        (1...64).contains(nickname.count) && drafts.nickname.text != drafts.nickname.initialText
    }

    var body: some View {
        SettingsScreen(title: String(localized: "个人资料")) {
            if let me = appState.me {
                VStack(spacing: capsuleGap) {
                    AccountAvatarView(displayName: me.accountLabel,
                                      source: appState.accountAvatarSource, size: avatarSize)
                    NavigationLink {
                        AvatarSettingsView(draft: $drafts.avatar)
                    } label: {
                        Text(String(localized: "编辑照片"))
                            .font(SettingsStyle.text(SettingsStyle.footnoteSize, weight: .medium))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                            .padding(.horizontal, 14)
                            .frame(height: capsuleHeight)
                            .overlay {
                                Capsule().strokeBorder(AppTheme.secondaryControlStroke(colorScheme),
                                                       lineWidth: 1)
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 6)

                SettingsSection {
                    SettingsRowContainer(verticalPadding: 14) {
                        HStack(spacing: 16) {
                            Text(String(localized: "Nickname"))
                                .font(SettingsStyle.text(SettingsStyle.labelSize))
                                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                            TextField(String(localized: "Nickname"), text: $drafts.nickname.text)
                                .textContentType(.nickname)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(SettingsStyle.text(SettingsStyle.labelSize))
                                .foregroundStyle(SettingsStyle.ink(colorScheme))
                                .focused($nicknameFocused)
                                .submitLabel(.done)
                                .onSubmit(save)
                        }
                    }
                }

                SettingsSection {
                    SettingsNavigationRow(icon: "anthropicon.email",
                                          title: String(localized: "Email"),
                                          value: me.email,
                                          destination: AccountIdentitySettingsView(mode: .email, draft: $drafts.email))
                    SettingsRowDivider()
                    SettingsNavigationRow(icon: "anthropicon.key",
                                          title: String(localized: "Password"),
                                          destination: PasswordSettingsView(draft: $drafts.password))
                }
            }
        }
        .textFieldStyle(.plain)
        .disabled(drafts.nickname.isWorking)
        .toolbar {
            SheetSaveToolbar(isWorking: drafts.nickname.isWorking, saveDisabled: !canSave, onSave: save)
        }
        .task {
            guard !drafts.nickname.didInitialize else { return }
            drafts.nickname.didInitialize = true
            drafts.nickname.text = appState.me?.displayName ?? ""
            drafts.nickname.initialText = drafts.nickname.text
        }
        .noticeRouter($notice)
    }

    private func save() {
        guard canSave, !drafts.nickname.isWorking else { return }
        nicknameFocused = false
        drafts.nickname.isWorking = true
        let value = nickname
        Task {
            await Task.yield()
            defer { drafts.nickname.isWorking = false }
            do {
                try await appState.updateAccountProfile(displayName: value)
                drafts.nickname.text = value
                drafts.nickname.initialText = value
            } catch {
                notice = RoutedNotice(.toast, title: String(localized: "Account update failed"),
                                      detail: error.localizedDescription,
                                      dismissTitle: String(localized: "OK"))
            }
        }
    }
}
