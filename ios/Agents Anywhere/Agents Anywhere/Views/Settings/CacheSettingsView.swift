import SwiftUI

/// Local cache controls: current usage, the user-selected budget (one menu
/// row), and a clear action that keeps user work (drafts, queued messages,
/// notifications) and pinned sessions.
struct CacheSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var usage: LocalCacheUsage?
    @State private var imageBytes: Int64?
    @State private var limit = LocalCachePolicy.current
    @State private var freeBytes: Int64?
    @State private var confirmsClear = false
    @State private var isWorking = false

    private var service: LocalCacheService? {
        appState.nativeChatServices?.localCache
    }

    /// The byte budget the store enforces for the current choice.
    private var budget: Int64 {
        LocalCachePolicy.effectiveLimit(for: limit, freeBytes: freeBytes)
    }

    private var usageText: String {
        guard let usage else { return "—" }
        return "\(LocalCachePolicy.formatted(usage.bytes)) / \(LocalCachePolicy.formatted(budget))"
    }

    private var progress: Double {
        guard let usage, budget > 0 else { return 0 }
        return min(1, max(0, Double(usage.bytes) / Double(budget)))
    }

    private var imageUsageText: String {
        guard let imageBytes else { return "—" }
        let ceiling = service?.imageByteLimit ?? Int64(AttachmentImageCache.defaultByteLimit)
        return "\(LocalCachePolicy.formatted(imageBytes)) / \(LocalCachePolicy.formatted(ceiling))"
    }

    private var limitSelection: Binding<String> {
        Binding(
            get: { String(limit.rawValue) },
            set: { raw in
                let option = LocalCacheLimit.resolve(storedRawValue: Int(raw))
                guard option != limit else { return }
                choose(option)
            })
    }

    var body: some View {
        SettingsScreen(title: String(localized: "Cache")) {
            SettingsSection(footer: String(localized: "Sessions: cached message rows, SubAgent activity and attachment previews. Images: full-size attachment images you opened, kept separately up to 512 MB and not counted in the limit.")) {
                SettingsRowContainer(verticalPadding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(String(localized: "Used"))
                                .font(SettingsStyle.text(SettingsStyle.labelSize))
                                .foregroundStyle(SettingsStyle.ink(colorScheme))
                            Spacer(minLength: 8)
                            Text(usageText)
                                .font(SettingsStyle.text(SettingsStyle.labelSize))
                                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        }
                        ProgressView(value: progress)
                            .tint(SettingsStyle.controlTint(colorScheme))
                        if let usage {
                            Text(String(localized: "\(usage.sessions) sessions cached"))
                                .font(SettingsStyle.text(13))
                                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // These rows have no icon column, so the hairline starts
                // at the row padding.
                SettingsRowDivider(leading: SettingsStyle.rowPadding)
                SettingsRowContainer(verticalPadding: 14) {
                    HStack(spacing: 8) {
                        Text(String(localized: "Image cache"))
                            .font(SettingsStyle.text(SettingsStyle.labelSize))
                            .foregroundStyle(SettingsStyle.ink(colorScheme))
                        Spacer(minLength: 8)
                        Text(imageUsageText)
                            .font(SettingsStyle.text(SettingsStyle.labelSize))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            SettingsSection(footer: String(localized: "Automatic keeps up to 1 GB and never more than a fifth of the free space. Over the limit, the sessions opened longest ago are removed whole at launch or when the app goes to the background. Pinned, open and running sessions and sessions with a draft or queued message are kept.")) {
                SettingsMenuRow(
                    icon: "anthropicon.archive",
                    title: String(localized: "Cache limit"),
                    value: limit.title,
                    options: LocalCacheLimit.allCases.map {
                        SettingsMenuOption(id: String($0.rawValue), title: $0.title)
                    },
                    selection: limitSelection)
                    .disabled(isWorking || service == nil)
            }

            SettingsSection(footer: String(localized: "Drafts, queued messages and notification state are kept.")) {
                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    HStack(spacing: SettingsStyle.iconGap) {
                        AppSymbol("anthropicon.trash", fixed: SettingsStyle.rowIconSize("anthropicon.trash"))
                            .frame(width: SettingsStyle.iconFrame)
                        Text(String(localized: "Clear cache"))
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
                .disabled(isWorking || service == nil)
            }
        }
        .task { await refresh() }
        .confirmationDialog(String(localized: "Clear cached session content?"),
                            isPresented: $confirmsClear, titleVisibility: .visible) {
            Button(String(localized: "Clear cache"), role: .destructive) {
                Task { await clear() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This removes cached message rows, SubAgent activity, attachment previews and cached images. Drafts and queued messages stay."))
        }
        .popupHaptic(confirmsClear)
    }

    private func refresh() async {
        freeBytes = await Task.detached(priority: .utility) {
            LocalCachePolicy.deviceFreeBytes()
        }.value
        guard let service else { return }
        usage = await service.usage()
        imageBytes = await service.imageUsage()
    }

    private func choose(_ option: LocalCacheLimit) {
        limit = option
        guard let service else { return }
        isWorking = true
        Task {
            usage = await service.setLimit(option)
            isWorking = false
        }
    }

    private func clear() async {
        guard let service else { return }
        isWorking = true
        let before = usage
        usage = await service.clearCache()
        imageBytes = await service.imageUsage()
        isWorking = false
        ClientDiagnosticsLog.shared.record(
            kind: "cache.clear",
            detail: [
                "beforeBytes": String(before?.bytes ?? 0),
                "beforeSessions": String(before?.sessions ?? 0),
                "afterBytes": String(usage?.bytes ?? 0),
                "afterSessions": String(usage?.sessions ?? 0),
            ],
            dedupe: false
        )
    }
}
