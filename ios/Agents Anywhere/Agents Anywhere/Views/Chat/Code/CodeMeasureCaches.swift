#if canImport(UIKit)
import Foundation

/// Revert switch for the measurement caches added after b1920 (the Code-page
/// typography memo, the font memo and the larger shared-document budget).
///
/// b1920 drawer-close stacks (cPx7 1867 rows 202 ms, SI8t 3000 rows 208 ms)
/// spent the landing frame in `TimelineListLayout.prepare → estimateKind →
/// codePageTypography → MarkdownFontFactory.font` and in re-parsing replies
/// the 48-entry document share had already evicted. Read once per launch; a
/// device restores the previous uncached behavior with
/// `defaults write <bundle-id> CodeMeasureCaches.enabled -bool NO` and a
/// relaunch, no rebuild.
nonisolated enum CodeMeasureCaches {
    static let enabled: Bool = {
        guard let value = UserDefaults.standard.object(
            forKey: "CodeMeasureCaches.enabled") as? Bool else { return true }
        return value
    }()
}
#endif
