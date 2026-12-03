import Foundation
import Testing
@testable import ClientCore

@Suite(.serialized) struct LocalCachePolicyTests {
    @Test func limitOptionsAreAutomaticPlusFourFixedSizes() {
        #expect(LocalCacheLimit.defaultValue == .automatic)
        #expect(LocalCacheLimit.allCases == [.automatic, .mb512, .gb1, .gb2, .gb5])
        #expect(LocalCacheLimit.automatic.bytes == nil)
        #expect(LocalCacheLimit.mb512.bytes == 536_870_912)
        #expect(LocalCacheLimit.gb1.bytes == 1_073_741_824)
        #expect(LocalCacheLimit.gb5.bytes == 5_368_709_120)
    }

    @Test func retiredStoredValuesResolveToCurrentOptions() {
        #expect(LocalCacheLimit.resolve(storedRawValue: nil) == .automatic)
        #expect(LocalCacheLimit.resolve(storedRawValue: 268_435_456) == .mb512)
        #expect(LocalCacheLimit.resolve(storedRawValue: -1) == .automatic)
        #expect(LocalCacheLimit.resolve(storedRawValue: 1_073_741_824) == .gb1)
        #expect(LocalCacheLimit.resolve(storedRawValue: 999) == .automatic)
    }

    @Test func migrationRewritesOnlyRetiredValues() throws {
        let name = "aa-cache-policy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = LocalCachePolicy.key

        // Never chose: nothing is written, the default (Automatic) applies.
        LocalCachePolicy.migrateStoredValue(defaults)
        #expect(defaults.object(forKey: key) == nil)

        defaults.set(268_435_456, forKey: key)
        LocalCachePolicy.migrateStoredValue(defaults)
        #expect(defaults.integer(forKey: key) == LocalCacheLimit.mb512.rawValue)

        defaults.set(-1, forKey: key)
        LocalCachePolicy.migrateStoredValue(defaults)
        #expect(defaults.integer(forKey: key) == LocalCacheLimit.automatic.rawValue)

        // An explicit 1 GB choice is a current option and stays.
        defaults.set(1_073_741_824, forKey: key)
        LocalCachePolicy.migrateStoredValue(defaults)
        #expect(defaults.integer(forKey: key) == 1_073_741_824)
    }

    @Test func anUnknownStoredValueFallsBackToTheDefault() {
        let previous = UserDefaults.standard.object(forKey: LocalCachePolicy.key)
        defer { UserDefaults.standard.set(previous, forKey: LocalCachePolicy.key) }
        UserDefaults.standard.set(999, forKey: LocalCachePolicy.key)
        #expect(LocalCachePolicy.current == .defaultValue)
    }

    @Test func effectiveLimitPrefersTheChoiceThenAutomaticOfFreeSpace() {
        #expect(LocalCachePolicy.effectiveLimit(for: .gb2, freeBytes: 1_000) == 2_147_483_648)
        // Automatic: min(1 GiB, free / 5), 1 GiB when free space is unknown.
        #expect(LocalCachePolicy.effectiveLimit(for: .automatic, freeBytes: 2_000_000_000) == 400_000_000)
        #expect(LocalCachePolicy.effectiveLimit(for: .automatic, freeBytes: 100_000_000_000) == 1_073_741_824)
        #expect(LocalCachePolicy.effectiveLimit(for: .automatic, freeBytes: nil) == 1_073_741_824)
    }
}
