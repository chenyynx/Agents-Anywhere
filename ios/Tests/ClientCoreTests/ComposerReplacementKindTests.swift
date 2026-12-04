import Foundation
import Testing
@testable import ClientCore

@Suite @MainActor struct ComposerReplacementKindTests {
    @Test func archivedBeatsControlledElsewhereBeatsReadOnly() {
        #expect(ComposerReplacementKind.resolve(archived: true, takeover: false, readOnly: true) == .archived)
        #expect(ComposerReplacementKind.resolve(archived: false, takeover: false, readOnly: true) == .controlledElsewhere)
        #expect(ComposerReplacementKind.resolve(archived: false, takeover: true, readOnly: true) == .readOnly)
        #expect(ComposerReplacementKind.resolve(archived: false, takeover: true) == nil)
    }

    @Test func unknownMetadataNeverReplacesTheComposer() {
        #expect(ComposerReplacementKind.resolve(archived: false, takeover: nil) == nil)
    }

    @Test func onlyControlledElsewhereOffersTakeover() {
        #expect(ComposerReplacementKind.controlledElsewhere.offersTakeover)
        #expect(!ComposerReplacementKind.archived.offersTakeover)
        #expect(!ComposerReplacementKind.readOnly.offersTakeover)
    }

    @Test func theReadOnlyBarSwitchDefaultsOnAndCanBeTurnedOff() {
        // A developer machine may carry the key; the default is what is under
        // test here.
        UserDefaults.standard.removeObject(forKey: ReadOnlyReplacementBarSettings.defaultsKey)
        #expect(ReadOnlyReplacementBarSettings.isEnabled)
        ReadOnlyReplacementBarSettings.override = false
        defer { ReadOnlyReplacementBarSettings.override = nil }
        #expect(!ReadOnlyReplacementBarSettings.isEnabled)
    }
}
