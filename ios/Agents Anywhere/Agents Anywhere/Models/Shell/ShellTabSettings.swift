import Foundation
import Observation

/// The tab-shell A/B switch as an observable value, read from UserDefaults
/// once at launch and written back only when the toggle really changes.
///
/// `@AppStorage(tabsEnabledKey)` in `ChatShellView` re-ran the shell body on
/// every tab switch (b1902 `body.changes`: `_shellTabsEnabled changed` with
/// the value unchanged): AppStorage invalidates its view on unrelated
/// UserDefaults writes. This object's `tabsEnabled` changes only on a real
/// toggle, so the shell observes nothing else.
@MainActor @Observable
final class ShellTabSettings {
    /// UserDefaults key (Bool, default true): the phone shell hosts its pages
    /// in the persistent tab shell. Off falls back to the legacy drawer shell.
    nonisolated static let tabsEnabledKey = "aa.shell.tabs"

    static let shared = ShellTabSettings()

    /// Absent = on (matches the old AppStorage default).
    private(set) var tabsEnabled: Bool
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        tabsEnabled = defaults.object(forKey: Self.tabsEnabledKey) as? Bool ?? true
    }

    /// Writes only a real change; the same value notifies nobody.
    func setTabsEnabled(_ value: Bool) {
        guard value != tabsEnabled else { return }
        tabsEnabled = value
        defaults.set(value, forKey: Self.tabsEnabledKey)
    }
}
