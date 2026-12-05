import SwiftUI

struct AccountSettingsSheet: View {
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAccent.storageKey) private var accentValue = AppAccent.storageDefault.rawValue
    @AppStorage(LocalCachePolicy.key)
    private var cacheLimitRaw = LocalCacheLimit.defaultValue.rawValue
    @AppStorage(ShellStartPage.storageKey)
    private var startPageRaw = ShellStartPage.auto.rawValue
    @State private var confirmsSignOut = false
    @State private var signOutError: String?
    @State private var toasts = ChatToastStore()
    /// This sheet's own bottom toast slot (zone ⑥): a top overlay sat on the
    /// grabber and the close button (pp 2026-12-06 IMG_0183).
    @State private var toastHost = "account-settings-" + UUID().uuidString
    @State private var drafts = AccountSettingsDrafts()
    @State private var confirmsDiscard = false
#if AA_TIMELINE_PROBE
    @State private var diagnosticsPresented = false
#endif

    var body: some View {
        NavigationStack {
            SettingsScreen(title: String(localized: "Settings"),
                           close: close, closeDisabled: isWorking) {
                // Official order (IMG_0185/0190): account card, 账户, 应用,
                // 外观, sign out; 关于 lives behind the (i) key.
                if let me = appState.me {
                    accountCard(me)
                }
                accountSection
                appSection
                appearanceSection
                storageSection
                signOutSection
#if AA_TIMELINE_PROBE
                developerSection
#endif
                Text("Agents Anywhere · \(SettingsAboutView.version) (\(buildLabel))")
                    .font(.footnote)
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
            .refreshable { _ = await appState.refreshAccount() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsAboutView()
                    } label: {
                        // Official (i) key; the toolbar draws the glass disc.
                        AppSymbol("anthropicon.info", size: 19)
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                    }
                    .accessibilityLabel(Text(String(localized: "About")))
                }
            }
            .alert(String(localized: "Sign out?"), isPresented: $confirmsSignOut) {
                Button(String(localized: "Cancel"), role: .cancel) {}
                Button(String(localized: "Sign out"), role: .destructive, action: signOut)
            } message: {
                Text(String(localized: "Your saved credentials will be removed from this device. You will need to sign in again to reconnect."))
            }
            .popupHaptic(confirmsSignOut)
            .noticeRouter(.toast, title: String(localized: "Could not sign out"), message: $signOutError,
                          dismissTitle: String(localized: "OK"))
        }
        .overlay(alignment: .bottom) { BottomToastSlot(host: toastHost) }
        // Kill-switch fallback only (`BottomToast.enabled` NO): the old slot.
        .overlay(alignment: .top) { ChatToastNoticeSlot(store: toasts, isRetrying: false, onRetry: { _ in }) }
        .onChange(of: appState.accountError) { _, error in
            guard let error else { return }
            let posted = BottomToastCenter.shared.post(
                .notice(title: String(localized: "操作未完成"), detail: error, isFailure: true), host: toastHost)
            if !posted { toasts.update(source: "account", failure: .init(kind: .rejected, message: error)) }
            appState.dismissAccountError()
        }
        // Native sheet presentation can create a new hosting boundary on Mac.
        // Use the caller's store here and provide it to every settings subpage.
        .environment(appState)
        .appSheetPresentation(.expanded)
        .interactiveDismissDisabled(drafts.hasChanges || isWorking)
        .confirmDiscardChanges($confirmsDiscard) { dismiss() }
#if AA_TIMELINE_PROBE
        .sheet(isPresented: $diagnosticsPresented) { DiagnosticsPanel() }
#endif
    }

    // MARK: - Sections

    private func accountCard(_ me: AuthMe) -> some View {
        let role = me.role == .admin
            ? String(localized: "Administrator")
            : String(localized: "Member")
        let detail = [me.email, role].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 14) {
            AccountAvatarView(displayName: me.accountLabel,
                              source: appState.accountAvatarSource, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                // Official name is regular weight (IMG_0185 「个人」).
                Text(me.accountLabel)
                    .font(SettingsStyle.text(SettingsStyle.labelSize))
                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                Text(detail)
                    .font(SettingsStyle.text(SettingsStyle.valueSize))
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SettingsStyle.rowPadding)
        // Official card 165 px = 68.6 pt high (IMG_0185).
        .padding(.vertical, 16)
        .background(SettingsStyle.card(colorScheme),
                    in: RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous))
    }

    private var accountSection: some View {
        SettingsSection(String(localized: "Account")) {
            // Nickname, photo, email and password gathered on one page like
            // the official 个人资料 (IMG_0191).
            SettingsNavigationRow(icon: "anthropicon.userCircle",
                                  title: String(localized: "个人资料"),
                                  destination: ProfileSettingsView(drafts: $drafts))
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.notification",
                                  title: String(localized: "Notifications"),
                                  destination: NotificationSettingsView())
        }
    }

    private var appSection: some View {
        SettingsSection(String(localized: "应用")) {
            SettingsNavigationRow(icon: "anthropicon.settings",
                                  title: String(localized: "功能"),
                                  destination: FeaturesSettingsView())
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.connectors",
                                  title: String(localized: "Connectors"),
                                  destination: ConnectorsSettingsView())
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.cloud",
                                  title: String(localized: "Server"),
                                  value: appState.serverURL?.host,
                                  destination: SettingsServerView(toastHost: toastHost))
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.mobilePhone",
                                  title: String(localized: "手机控制"),
                                  value: phoneStatusText,
                                  destination: PhoneControlSettingsView())
            SettingsRowDivider()
            SettingsMenuRow(
                icon: "anthropicon.sidebar",
                title: String(localized: "起始页面"),
                value: (ShellStartPage(rawValue: startPageRaw) ?? .auto).title,
                options: ShellStartPage.allCases.map { page in
                    SettingsMenuOption(id: page.rawValue, title: page.title,
                                       symbol: symbol(for: page))
                },
                selection: $startPageRaw)
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.globe",
                                  title: String(localized: "Language"),
                                  value: SettingsLanguageView.currentLanguage,
                                  destination: SettingsLanguageView())
        }
    }

    private func symbol(for page: ShellStartPage) -> String {
        switch page {
        case .auto: return "anthropicon.sidebar"
        case .chat: return "anthropicon.chat"
        case .list: return "anthropicon.listBullet"
        }
    }

    /// 外观: the official three-tile card, then the app's own look settings
    /// in a header-less card under it.
    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.headerGap) {
            Text(String(localized: "Appearance"))
                .font(SettingsStyle.text(SettingsStyle.headerSize))
                .foregroundStyle(SettingsStyle.header(colorScheme))
                .padding(.leading, 20)
            AppearancePickerCard()
            SettingsSection {
                SettingsNavigationRow(icon: "anthropicon.image",
                                      title: String(localized: "应用图标"),
                                      destination: AppIconSettingsView())
                SettingsRowDivider()
                SettingsNavigationRow(icon: "anthropicon.palette",
                                      title: String(localized: "Accent color"),
                                      value: String(localized: AppAccent.resolve(accentValue).title),
                                      destination: AccentSettingsView())
                SettingsRowDivider()
                // One page: a shrunk real chat page plus the three ink wells
                // (pp 2026-11-22).
                SettingsNavigationRow(icon: "anthropicon.palette",
                                      title: String(localized: "链接与代码配色"),
                                      destination: CodeLinkColorSettingsView())
            }
            .padding(.top, 8)
        }
    }

    private var storageSection: some View {
        SettingsSection(String(localized: "Storage & diagnostics")) {
            SettingsNavigationRow(icon: "anthropicon.archive",
                                  title: String(localized: "Cache"),
                                  value: LocalCacheLimit.resolve(storedRawValue: cacheLimitRaw).title,
                                  destination: CacheSettingsView())
            SettingsRowDivider()
            SettingsNavigationRow(icon: "anthropicon.research",
                                  title: String(localized: "Diagnostics log"),
                                  showsStatusDot: true,
                                  destination: DiagnosticsLogSettingsView())
        }
    }

    private var phoneStatusText: String {
        guard let bridge = appState.phoneBridge else { return "" }
        guard bridge.isEnabled else { return String(localized: "未连接") }
        switch bridge.status {
        case .connected:
            return bridge.currentComputerName == nil
                ? String(localized: "等待电脑")
                : String(localized: "已连接")
        case .connecting:
            return String(localized: "连接中")
        case .off, .error(_):
            return String(localized: "未连接")
        }
    }

    private var signOutSection: some View {
        SettingsSection {
            Button {
                confirmsSignOut = true
            } label: {
                HStack(spacing: SettingsStyle.iconGap) {
                    // Official `anthropicon.logout` (bracket with the arrow
                    // leaving it, IMG_0190).
                    AppSymbol("anthropicon.logout", fixed: SettingsStyle.rowIconSize("anthropicon.logout"))
                        .frame(width: SettingsStyle.iconFrame)
                    Text(String(localized: "Sign out"))
                        .font(SettingsStyle.text(SettingsStyle.labelSize))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(SettingsStyle.danger(colorScheme))
                .padding(.horizontal, SettingsStyle.rowPadding)
                .padding(.vertical, SettingsStyle.rowVerticalPadding)
                .frame(minHeight: SettingsStyle.rowMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(appState.isAccountWorking)
        }
    }

#if AA_TIMELINE_PROBE
    private var developerSection: some View {
        SettingsSection(String(localized: "开发者")) {
            SettingsDisclosureRow(icon: "anthropicon.settings",
                                  title: String(localized: "诊断与日志"),
                                  value: buildLabel) {
                diagnosticsPresented = true
            }
        }
    }
#endif

    private var buildLabel: String {
        "b\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")"
    }

    private var isWorking: Bool { appState.isAccountWorking || drafts.isWorking }

    private func close() {
        guard !isWorking else { return }
        if drafts.hasChanges { confirmsDiscard = true } else { dismiss() }
    }

    private func signOut() {
        do { try appState.signOutAndDeleteCredentials(); dismiss() }
        catch { signOutError = error.localizedDescription }
    }
}
