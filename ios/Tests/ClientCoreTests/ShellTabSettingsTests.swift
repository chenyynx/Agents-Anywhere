import Foundation
import Observation
import Synchronization
import Testing
@testable import ClientCore

/// `ShellTabSettings` replaced `@AppStorage("aa.shell.tabs")` in the shell
/// (batch 1, 2026-12-02): it must read once, stay silent on same-value
/// writes, and notify and persist on a real toggle.
@MainActor @Suite struct ShellTabSettingsTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "ShellTabSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test func absentKeyReadsAsEnabled() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ShellTabSettings(defaults: defaults).tabsEnabled)
    }

    @Test func initialValueIsReadFromUserDefaults() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: ShellTabSettings.tabsEnabledKey)
        #expect(!ShellTabSettings(defaults: defaults).tabsEnabled)
        defaults.set(true, forKey: ShellTabSettings.tabsEnabledKey)
        #expect(ShellTabSettings(defaults: defaults).tabsEnabled)
    }

    @Test func keyMatchesTheShippedKey() {
        #expect(ShellTabSettings.tabsEnabledKey == "aa.shell.tabs")
    }

    @Test func writingTheSameValueDoesNotNotify() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: ShellTabSettings.tabsEnabledKey)
        let settings = ShellTabSettings(defaults: defaults)
        let fired = Mutex(0)
        withObservationTracking { _ = settings.tabsEnabled } onChange: { fired.withLock { $0 += 1 } }
        settings.setTabsEnabled(true)
        settings.setTabsEnabled(true)
        #expect(fired.withLock { $0 } == 0)
        #expect(settings.tabsEnabled)
    }

    /// Unrelated UserDefaults writes (what made AppStorage re-run the shell)
    /// must not reach observers either.
    @Test func unrelatedDefaultsWritesDoNotNotify() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ShellTabSettings(defaults: defaults)
        let fired = Mutex(0)
        withObservationTracking { _ = settings.tabsEnabled } onChange: { fired.withLock { $0 += 1 } }
        defaults.set(42, forKey: "aa.unrelated")
        #expect(fired.withLock { $0 } == 0)
    }

    @Test func writingADifferentValueNotifiesOnceAndPersists() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ShellTabSettings(defaults: defaults)
        #expect(settings.tabsEnabled)
        let fired = Mutex(0)
        withObservationTracking { _ = settings.tabsEnabled } onChange: { fired.withLock { $0 += 1 } }
        settings.setTabsEnabled(false)
        #expect(fired.withLock { $0 } == 1)
        #expect(!settings.tabsEnabled)
        #expect(defaults.object(forKey: ShellTabSettings.tabsEnabledKey) as? Bool == false)
        // A fresh read (next launch) sees the persisted value.
        #expect(!ShellTabSettings(defaults: defaults).tabsEnabled)
        // Re-armed observer: a second real toggle notifies once more.
        let again = Mutex(0)
        withObservationTracking { _ = settings.tabsEnabled } onChange: { again.withLock { $0 += 1 } }
        settings.setTabsEnabled(false)
        #expect(again.withLock { $0 } == 0)
        settings.setTabsEnabled(true)
        #expect(again.withLock { $0 } == 1)
        #expect(defaults.bool(forKey: ShellTabSettings.tabsEnabledKey))
    }
}
