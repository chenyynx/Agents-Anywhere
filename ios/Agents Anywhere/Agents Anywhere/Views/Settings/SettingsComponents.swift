import SwiftUI

struct SettingsLanguageView: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        SettingsScreen(title: String(localized: "Language")) {
            SettingsSection(footer: String(localized: "Choose English or Simplified Chinese in the app's iOS language settings. Without an override, the app follows your preferred system language.")) {
                SettingsRowLabelContent(icon: "anthropicon.globe",
                                        title: String(localized: "Current language"),
                                        value: Self.currentLanguage, showsChevron: false)
            }
            SettingsSection {
                SettingsDisclosureRow(icon: "anthropicon.arrowUpRight",
                                      title: String(localized: "Open iOS Settings"),
                                      showsChevron: false) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            }
        }
    }

    static var currentLanguage: String {
        Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? "简体中文" : "English"
    }
}

struct SettingsServerView: View {
    /// The presenting sheet's scoped toast slot (AccountSettingsSheet), so
    /// the copy confirmation lands in the same pill as every other toast.
    var toastHost: String?
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsScreen(title: String(localized: "Server")) {
            SettingsSection(footer: appState.restoreConnectionError) {
                HStack(spacing: SettingsStyle.iconGap) {
                    AppSymbol("anthropicon.cloud", fixed: SettingsStyle.rowIconSize("anthropicon.cloud"))
                        .frame(width: SettingsStyle.iconFrame)
                        .foregroundStyle(SettingsStyle.icon(colorScheme))
                    Text(String(localized: "Status"))
                        .font(SettingsStyle.text(SettingsStyle.labelSize))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    Spacer(minLength: 8)
                    // Same 8 pt dot as the diagnostics row; connected wears
                    // the connectors' `success000`, offline the secondary ink.
                    Circle()
                        .fill(appState.isServerConnected
                              ? ConnectorStyle.successInk(colorScheme)
                              : SettingsStyle.secondary(colorScheme))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(appState.isServerConnected
                         ? String(localized: "Connected")
                         : String(localized: "Offline"))
                        .font(SettingsStyle.text(SettingsStyle.valueSize))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                }
                .padding(.horizontal, SettingsStyle.rowPadding)
                .padding(.vertical, SettingsStyle.rowVerticalPadding)
                .frame(minHeight: SettingsStyle.rowMinHeight)
            }
            if let url = appState.serverURL {
                SettingsSection {
                    Button {
                        copy(url)
                    } label: {
                        HStack(spacing: SettingsStyle.iconGap) {
                            AppSymbol("anthropicon.globe", fixed: SettingsStyle.rowIconSize("anthropicon.globe"))
                                .frame(width: SettingsStyle.iconFrame)
                                .foregroundStyle(SettingsStyle.icon(colorScheme))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "Address"))
                                    .font(SettingsStyle.text(SettingsStyle.labelSize))
                                    .foregroundStyle(SettingsStyle.ink(colorScheme))
                                Text(Self.displayAddress(url))
                                    .font(SettingsStyle.text(SettingsStyle.valueSize))
                                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            AppSymbol("anthropicon.copy", fixed: SettingsStyle.rowIconSize("anthropicon.copy"))
                                .foregroundStyle(SettingsStyle.icon(colorScheme))
                                .accessibilityLabel(String(localized: "Copy server address"))
                        }
                        .padding(.horizontal, SettingsStyle.rowPadding)
                        .padding(.vertical, SettingsStyle.rowVerticalPadding)
                        .frame(minHeight: SettingsStyle.rowMinHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            copy(url)
                        } label: {
                            Label(String(localized: "Copy server address"), appSymbol: "anthropicon.copy")
                        }
                    }
                }
            }
        }
    }

    /// Host and a non-default port, without the scheme: the page title
    /// already says what it is (IMG_0198 showed the raw URL in a monospaced
    /// line).
    static func displayAddress(_ url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    private func copy(_ url: URL) {
        UIPasteboard.general.string = url.absoluteString
        BottomToastCenter.shared.post(
            .notice(title: String(localized: "Copied"), detail: nil, isFailure: false), host: toastHost)
    }
}

struct SettingsAboutView: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsScreen(title: String(localized: "About")) {
            SettingsSection {
                SettingsRowLabelContent(icon: "anthropicon.info",
                                        title: String(localized: "Version"),
                                        value: Self.version, showsChevron: false)
                SettingsRowDivider(leading: SettingsStyle.rowPadding)
                SettingsRowLabelContent(icon: "anthropicon.frameHash",
                                        title: String(localized: "Build"),
                                        value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—",
                                        showsChevron: false)
            }
            SettingsSection {
                // The privacy policy moved here from the settings root with
                // 关于 behind the (i) key (official layout, 2026-12-06).
                SettingsNavigationRow(icon: "anthropicon.lockShield",
                                      title: String(localized: "privacyPolicy.title"),
                                      destination: PrivacyPolicyContent())
                SettingsRowDivider()
                SettingsNavigationRow(icon: "anthropicon.file",
                                      title: String(localized: "Open-source notices"),
                                      destination: OpenSourceNoticesView())
            }
        }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
}

private struct OpenSourceNoticesView: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SettingsScreen(title: String(localized: "Open-source notices")) {
            SettingsSection {
                SettingsRowContainer(verticalPadding: 16) {
                    Text(license)
                        .font(.footnote.monospaced())
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var license: String {
        Bundle.main.url(forResource: "Lucide", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "Lucide · ISC"
    }
}
