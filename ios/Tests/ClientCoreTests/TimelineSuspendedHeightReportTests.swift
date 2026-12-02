import Foundation
import Testing
@testable import ClientCore

/// b1926: a cached open's first geometry reports arrive while the page is
/// suspended under the closing drawer. They must be kept (and land during
/// the first paint), never dropped — the drop left the 1 pt late correction.
@Suite struct TimelineSuspendedHeightReportTests {
    @Test func notSuspendedAlwaysAppliesDirectly() {
        for enabled in [true, false] {
            for firstPaint in [true, false] {
                #expect(TimelineSuspendedHeightReport.action(
                    navigationSuspended: false, enabled: enabled,
                    firstPaintUnderTransition: firstPaint) == .apply)
            }
        }
    }

    @Test func switchOffRestoresTheDrop() {
        for firstPaint in [true, false] {
            #expect(TimelineSuspendedHeightReport.action(
                navigationSuspended: true, enabled: false,
                firstPaintUnderTransition: firstPaint) == .drop)
        }
    }

    @Test func firstPaintLandsSoonOtherSuspensionsWaitForResume() {
        #expect(TimelineSuspendedHeightReport.action(
            navigationSuspended: true, enabled: true,
            firstPaintUnderTransition: true) == .parkAndLandSoon)
        #expect(TimelineSuspendedHeightReport.action(
            navigationSuspended: true, enabled: true,
            firstPaintUnderTransition: false) == .park)
    }
}
