import CoreGraphics
import Testing
@testable import ClientCore

@Suite struct SendFlightTuningTests {
    @Test func defaultsAreTheShippedCourse() {
        let tuning = SendFlightTuning()
        #expect(tuning == SendFlightTuning().clamped)
        #expect(tuning.launchY == 0)
        #expect(tuning.duration == 0.30)
    }

    @Test func valuesClampToTheirRanges() {
        var tuning = SendFlightTuning()
        tuning.duration = 99
        tuning.bounce = -1
        tuning.controlX = 4
        tuning.controlY = -2
        tuning.fillDuration = 9
        tuning.launchY = -5
        tuning.landingDelay = 9
        tuning.popResponse = 0
        tuning.popDamping = 9
        tuning.popScale = 0
        tuning.popOffset = 200
        let clamped = tuning.clamped
        #expect(clamped.duration == SendFlightTuning.Limits.duration.upperBound)
        #expect(clamped.bounce == SendFlightTuning.Limits.bounce.lowerBound)
        #expect(clamped.controlX == SendFlightTuning.Limits.control.upperBound)
        #expect(clamped.controlY == SendFlightTuning.Limits.control.lowerBound)
        #expect(clamped.fillDuration == SendFlightTuning.Limits.fill.upperBound)
        #expect(clamped.launchY == SendFlightTuning.Limits.launchY.lowerBound)
        #expect(clamped.landingDelay == SendFlightTuning.Limits.landing.upperBound)
        #expect(clamped.popResponse == SendFlightTuning.Limits.popResponse.lowerBound)
        #expect(clamped.popDamping == SendFlightTuning.Limits.popDamping.upperBound)
        #expect(clamped.popScale == SendFlightTuning.Limits.popScale.lowerBound)
        #expect(clamped.popOffset == SendFlightTuning.Limits.popOffset.upperBound)
    }

    @Test func nonFiniteValuesFallBackToDefaults() {
        var tuning = SendFlightTuning()
        tuning.duration = .nan
        tuning.bounce = .infinity
        let clamped = tuning.clamped
        #expect(clamped.duration == 0.30)
        #expect(clamped.bounce == 0.15)
    }

    @Test func theLabTriggerIsExact() {
        #expect(AnimationLabCommand.matches("/1013"))
        #expect(AnimationLabCommand.matches("  /1013\n"))
        #expect(!AnimationLabCommand.matches("/1013 你好"))
        #expect(!AnimationLabCommand.matches("/101"))
    }

    @Test func theSummaryCarriesEveryValue() {
        let summary = SendFlightTuning().summary
        for key in ["duration=", "bounce=", "controlX=", "controlY=",
                    "fill=", "launchY=", "landing=", "popResponse=",
                    "popDamping=", "popScale=", "popOffset="] {
            #expect(summary.contains(key))
        }
    }
}
