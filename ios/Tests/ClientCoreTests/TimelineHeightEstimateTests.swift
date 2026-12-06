import Foundation
import Testing
@testable import ClientCore

/// The chat row's content-aware estimate floor.
///
/// b2043 (2026-12-06 08:44:57 and 08:45:05) laid one-line chat rows out at
/// 44 pt while their content measured 52–53 pt, so every short row corrected
/// by 8–9 pt when it first drew and moved the content under the reader. The
/// floor is now the smallest height those rows actually take; these tests pin
/// the arithmetic so a later edit cannot quietly put it back.
@Suite struct TimelineHeightEstimateTests {
    private func estimate(_ text: String, minimum: CGFloat) -> CGFloat {
        TimelineHeightEstimate.height(
            rows: [TimelineHeightEstimate.TextRow(text: text)],
            width: 361,
            bodySize: 17,
            lineSpacing: 5,
            paragraphSpacing: 10,
            minimum: minimum)
    }

    @Test func aShortRowTakesTheChatFloor() {
        // A one-line message: the line box is far below the floor, so the
        // floor is the answer — 52, the measured height of these rows.
        let height = estimate("好的", minimum: TimelineHeightEstimate.chatRowMinimumHeight)
        #expect(height == TimelineHeightEstimate.chatRowMinimumHeight)
        #expect(height == 52)
    }

    @Test func theChatFloorIsAboveTheGenericTextField() {
        // The generic text floor is still 44 (prompts, official estimator).
        // Keeping them apart is the point: raising the generic one would also
        // lift every non-chat row.
        #expect(TimelineHeightEstimate.chatRowMinimumHeight == 52)
        #expect(TimelineHeightEstimate.officialMinimum == 44)
        #expect(TimelineHeightEstimate.chatRowMinimumHeight
                > TimelineHeightEstimate.officialMinimum)
    }

    @Test func aLongRowStillGrowsPastTheFloor() {
        let long = String(repeating: "这是一段很长的中文内容，用来撑开好几行的高度。", count: 20)
        let height = estimate(long, minimum: TimelineHeightEstimate.chatRowMinimumHeight)
        #expect(height > TimelineHeightEstimate.chatRowMinimumHeight * 3)
    }

    @Test func anEmptyWidthFallsBackToTheMinimum() {
        // `prepare` can run before the column width is known; the estimate
        // must not return 0 there.
        let height = TimelineHeightEstimate.height(
            rows: [TimelineHeightEstimate.TextRow(text: "你好")],
            width: 0,
            bodySize: 17,
            lineSpacing: 5,
            paragraphSpacing: 10,
            minimum: TimelineHeightEstimate.chatRowMinimumHeight)
        #expect(height >= TimelineHeightEstimate.chatRowMinimumHeight)
    }
}
