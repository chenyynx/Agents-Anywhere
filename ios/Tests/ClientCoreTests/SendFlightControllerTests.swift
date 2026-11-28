import CoreGraphics
import Testing
@testable import ClientCore

/// The send flight is the official `SendFlight` contract reduced to what the
/// Code page needs: skip on the three system flags, hide the pending row while
/// the copy is airborne, follow the row's own bubble frame, and reveal the row
/// when the copy lands (or when anything cancels it).
@Suite struct SendFlightControllerTests {
    private func liveController() -> SendFlightController {
        let controller = SendFlightController()
        controller.environmentProvider = {
            SendFlightController.Environment(
                reduceMotion: false, voiceOver: false, lowPowerMode: false)
        }
        return controller
    }

    @Test func theOfficialSkipFlagsAreTheThreeSystemStates() {
        #expect(SendFlightController.skipsAnimation(.init(
            reduceMotion: true, voiceOver: false, lowPowerMode: false)))
        #expect(SendFlightController.skipsAnimation(.init(
            reduceMotion: false, voiceOver: true, lowPowerMode: false)))
        #expect(SendFlightController.skipsAnimation(.init(
            reduceMotion: false, voiceOver: false, lowPowerMode: true)))
        #expect(!SendFlightController.skipsAnimation(.init(
            reduceMotion: false, voiceOver: false, lowPowerMode: false)))
    }

    @Test func aSkippedSystemLeavesTheRowVisible() {
        let controller = SendFlightController()
        controller.environmentProvider = {
            SendFlightController.Environment(
                reduceMotion: false, voiceOver: false, lowPowerMode: true)
        }
        controller.begin(sessionID: "s", pendingID: "p1", text: "你好",
                         source: CGRect(x: 20, y: 600, width: 120, height: 45))
        #expect(controller.flight == nil)
        #expect(controller.hiddenPendingID == nil)
    }

    @Test func theFlightHidesItsRowUntilTheBubbleReportsAndItLands() async throws {
        let controller = liveController()
        controller.begin(sessionID: "s", pendingID: "p1", text: "你好",
                         source: CGRect(x: 20, y: 600, width: 120, height: 45))
        #expect(controller.flight?.pendingID == "p1")
        #expect(controller.hiddenPendingID == "p1")

        // A report from a different pending record must not move this copy.
        controller.bubbleFrameDidChange(
            pendingID: "p2", frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        #expect(controller.flight?.target == nil)

        let target = CGRect(x: 200, y: 300, width: 120, height: 45)
        controller.bubbleFrameDidChange(pendingID: "p1", frame: target)
        #expect(controller.flight?.target == .some(target))
        // A live frame alone must not freeze the course: the row is still
        // moving with the keyboard and the bottom follow.
        #expect(controller.flight?.launchTarget == nil)

        controller.land()
        // The row is revealed first; the copy leaves one frame later so the
        // two view trees cannot open a one-frame hole.
        #expect(controller.hiddenPendingID == nil)
        try await eventually { controller.flight == nil }
    }

    @Test func aSecondSendLandsTheFirstFlight() {
        let controller = liveController()
        controller.begin(sessionID: "s", pendingID: "p1", text: "第一条",
                         source: CGRect(x: 20, y: 600, width: 120, height: 45))
        controller.begin(sessionID: "s", pendingID: "p2", text: "第二条",
                         source: CGRect(x: 20, y: 600, width: 140, height: 45))
        #expect(controller.flight?.pendingID == "p2")
        #expect(controller.hiddenPendingID == "p2")
    }

    @Test func aLayoutFinalFrameFreezesTheCourseWithoutTheKeyboard() async throws {
        let controller = liveController()
        let source = CGRect(x: 20, y: 600, width: 120, height: 45)
        controller.begin(sessionID: "s", pendingID: "p1", text: "你好",
                         source: source, style: .flyIn)
        let live = CGRect(x: 200, y: 520, width: 120, height: 45)
        let final = CGRect(x: 200, y: 430, width: 120, height: 45)
        controller.bubbleFrameDidChange(pendingID: "p1", frame: live, finalFrame: final)
        #expect(controller.flight?.target == .some(final))
        #expect(controller.flight?.launchTarget == .some(final))
        // The start is frozen with the target: a late post_source must not
        // move it to the settled composer.
        #expect(controller.flight?.launchSource == .some(source))

        // A later live frame is the row still moving along its follow; it
        // must not retarget the frozen course.
        controller.bubbleFrameDidChange(pendingID: "p1",
                                        frame: live.offsetBy(dx: 0, dy: -20))
        #expect(controller.flight?.target == .some(final))
        #expect(controller.flight?.launchTarget == .some(final))

        try await eventually { controller.flight == nil }
        #expect(controller.hiddenPendingID == nil)
    }

    @Test func aPopStyleRevealsOnItsOwnTimer() async throws {
        let controller = liveController()
        controller.begin(sessionID: "s", pendingID: "p1", text: "你好",
                         source: CGRect(x: 20, y: 600, width: 120, height: 45),
                         style: .popInList)
        #expect(controller.flight?.style == .popInList)
        #expect(controller.hiddenPendingID == "p1")
        try await eventually { controller.flight == nil }
        #expect(controller.hiddenPendingID == nil)
    }

    @Test func aLaunchYDefersTheStartUntilTheComposerCrossesIt() async throws {
        var tuning = SendFlightTuning()
        tuning.launchY = 650
        var composer = CGRect(x: 20, y: 600, width: 120, height: 45)
        let controller = liveController()
        controller.tuningProvider = { tuning }
        controller.begin(sessionID: "s", pendingID: "p1", text: "你好",
                         source: composer, style: .flyIn,
                         sourceProvider: { composer })
        let live = CGRect(x: 200, y: 520, width: 120, height: 45)
        let final = CGRect(x: 200, y: 430, width: 120, height: 45)
        controller.bubbleFrameDidChange(pendingID: "p1", frame: live, finalFrame: final)
        #expect(controller.flight?.launchTarget == .some(final))
        // Below the requested Y the ascent must wait.
        #expect(controller.flight?.launchSource == nil)

        composer = composer.offsetBy(dx: 0, dy: 60)
        try await eventually { controller.flight?.launchSource != nil }
        #expect(controller.flight?.launchSource?.minY == 660)

        controller.land()
        try await eventually { controller.flight == nil }
    }

    @Test func anEmptyMessageOrRectNeverStarts() {
        let controller = liveController()
        controller.begin(sessionID: "s", pendingID: "p1", text: "",
                         source: CGRect(x: 20, y: 600, width: 120, height: 45))
        #expect(controller.flight == nil)
        controller.begin(sessionID: "s", pendingID: "p2", text: "你好",
                         source: .zero)
        #expect(controller.flight == nil)
        #expect(controller.hiddenPendingID == nil)
    }
}
