import SwiftUI

/// 功能: how chatting behaves, gathered on one page like the official
/// 「应用 › 功能」 row (IMG_0190). Two groups: the composer and the session
/// list. Rows and their storage keys are unchanged from the root list they
/// came from.
struct FeaturesSettingsView: View {
    @AppStorage(ProjectSidebarPreferences.sessionListKey) private var showsSessionList = ProjectSidebarPreferences.sessionListDefault
    @AppStorage(ProjectSidebarPreferences.compactSessionListKey) private var compactSessionList = ProjectSidebarPreferences.compactSessionListDefault
    @AppStorage(TimelineRenderModeSwitch.key)
    private var renderModeRaw = TimelineRenderMode.steps.rawValue
    @AppStorage(ComposerDeliverySetting.storageKey)
    private var deliveryRaw = ComposerDeliverySetting.defaultValue.rawValue
    @AppStorage(ComposerCommandsSetting.storageKey)
    private var commandsHidden = false

    private var renderMode: TimelineRenderMode {
        TimelineRenderMode(rawValue: renderModeRaw) ?? .steps
    }
    private var delivery: ComposerDelivery {
        ComposerDeliverySetting.resolve(deliveryRaw)
    }

    var body: some View {
        SettingsScreen(title: String(localized: "功能")) {
            SettingsSection(String(localized: "编写器")) {
                // Both choices are short enough for the official inline menu
                // row (value + up/down caret), so neither opens a page
                // (pp 2026-11-18).
                SettingsMenuRow(icon: "anthropicon.edit",
                                title: String(localized: "后续消息处理方式"),
                                value: delivery.title,
                                options: ComposerDelivery.allCases.map {
                                    SettingsMenuOption(id: $0.rawValue,
                                                       title: $0.title, symbol: $0.menuSymbol)
                                },
                                selection: $deliveryRaw)
                SettingsRowDivider()
                SettingsMenuRow(icon: "anthropicon.download",
                                title: String(localized: "工具渲染方式"),
                                value: renderMode.title,
                                options: TimelineRenderMode.allCases.map {
                                    SettingsMenuOption(id: $0.rawValue,
                                                       title: $0.title, symbol: $0.menuSymbol)
                                },
                                selection: $renderModeRaw)
                SettingsRowDivider()
                // Off by default: the key follows the runtime's slash-command
                // capability; on, it is hidden everywhere (pp 2026-11-20).
                SettingsToggleRow(icon: "anthropicon.scroll",
                                  title: String(localized: "隐藏指令图标"),
                                  isOn: $commandsHidden)
            }
            SettingsSection(String(localized: "Session list")) {
                SettingsToggleRow(icon: "anthropicon.folder",
                                  title: String(localized: "Project mode"),
                                  isOn: Binding(get: { !showsSessionList }, set: { showsSessionList = !$0 }))
                SettingsRowDivider()
                SettingsToggleRow(icon: "anthropicon.sidebar",
                                  title: String(localized: "Single-line sessions"),
                                  isOn: $compactSessionList,
                                  isEnabled: showsSessionList)
            }
        }
    }
}
