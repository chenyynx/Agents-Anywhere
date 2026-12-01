import SwiftUI

/// User-facing switches of the tab shell.
nonisolated enum ShellTabPreferences {
    /// UserDefaults key (Bool, default true): a hidden tab page parks its
    /// timeline's snapshot applies. The backlog lands in one apply after the
    /// switch settles; turning this off restores live background updates.
    static let hiddenPauseKey = SessionTimelinePreferences.hiddenPauseKey
    /// UserDefaults key (Bool, default true): the phone shell hosts its pages
    /// in the persistent tab shell. Off falls back to the legacy drawer shell
    /// (`ChatShellView.legacyShell`). Diagnostics A/B switch.
    static let tabsEnabledKey = "aa.shell.tabs"
}

/// The tab-shell A/B switch as an observable value, read from UserDefaults
/// once at launch and written back only when the toggle really changes.
///
/// `@AppStorage(tabsEnabledKey)` in `ChatShellView` re-ran the shell body on
/// every tab switch (b1900 `body.changes`: `_shellTabsEnabled changed` with
/// the value unchanged): AppStorage invalidates its view on unrelated
/// UserDefaults writes. This object's `tabsEnabled` changes only on a real
/// toggle, so the shell observes nothing else.
@MainActor @Observable
final class ShellTabSettings {
    static let shared = ShellTabSettings()

    /// Absent = on (matches the old AppStorage default).
    private(set) var tabsEnabled: Bool
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        tabsEnabled = defaults.object(forKey: ShellTabPreferences.tabsEnabledKey) as? Bool ?? true
    }

    /// Writes only a real change; the same value notifies nobody.
    func setTabsEnabled(_ value: Bool) {
        guard value != tabsEnabled else { return }
        tabsEnabled = value
        defaults.set(value, forKey: ShellTabPreferences.tabsEnabledKey)
    }
}

/// Metrics the tab shell imposes on the pages it hosts.
nonisolated enum ShellTabBarMetrics {
    /// The official app leaves 8.3 pt between a page's composer capsule and
    /// the Liquid Glass tab bar (109 build, 1179×2556 @3x screenshot).
    static let composerGap: CGFloat = 8
    /// The item row of the system tab bar. The bar is laid out explicitly now
    /// (the drawer the shell lives in ignores the system safe area, so the
    /// safe-area inset no longer arrives by itself); 49 pt is the bar's
    /// standard content height on iPhone.
    static let contentHeight: CGFloat = 49
}

/// True from a tab tap until the switch settles (~350 ms). Pages park data
/// applies for this window: a timeline refresh landing inside the switch
/// stacked on it and turned a ~150–200 ms switch into 300–570 ms (b1668).
///
/// A reference, not an environment `Bool`: flipping an environment value
/// invalidated every page that declared it (the whole session page body, the
/// timeline host) twice per switch, and the shell's own `@State` flip re-ran
/// the shell body and re-pushed the hosting controller's whole root view
/// (b1883: shellBody=3, hostSet=4–6 per switch). The object's identity never
/// changes, so only code that reads `isActive` (the timeline host's park gate,
/// haptic closures) observes the flip.
@MainActor @Observable
final class ShellTabTransitionGate {
    var isActive = false
}

private struct ShellTabTransitionGateKey: EnvironmentKey {
    static let defaultValue: ShellTabTransitionGate? = nil
}

extension EnvironmentValues {
    var shellTabTransitionGate: ShellTabTransitionGate? {
        get { self[ShellTabTransitionGateKey.self] }
        set { self[ShellTabTransitionGateKey.self] = newValue }
    }
}

private struct ShellTabBarActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ShellTabVisibleKey: EnvironmentKey {
    /// True outside the tab shell (the legacy drawer never hides a mounted
    /// page), so a page's lifecycle falls back to onAppear/onDisappear.
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether this tab page is the visible one. The tab shell keeps every
    /// visited page mounted and only flips visibility, so a page's "left the
    /// screen" work (drop the keyboard, leave the page registry) arrives here
    /// instead of through `onDisappear`, which no longer fires on a switch.
    var shellTabVisible: Bool {
        get { self[ShellTabVisibleKey.self] }
        set { self[ShellTabVisibleKey.self] = newValue }
    }
}

extension EnvironmentValues {
    /// True inside the bottom-tab shell. Pages use it for the extra composer
    /// gap; the legacy drawer shell leaves it false.
    var shellTabBarActive: Bool {
        get { self[ShellTabBarActiveKey.self] }
        set { self[ShellTabBarActiveKey.self] = newValue }
    }
}

private struct ComposerFocusEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False on a mounted tab page that is not visible. Two pages of the same
    /// session share one draft and one `isFocused`; only the visible page may
    /// mirror focus, or both editors fight for first responder and the
    /// keyboard drops.
    var composerFocusEnabled: Bool {
        get { self[ComposerFocusEnabledKey.self] }
        set { self[ComposerFocusEnabledKey.self] = newValue }
    }
}
