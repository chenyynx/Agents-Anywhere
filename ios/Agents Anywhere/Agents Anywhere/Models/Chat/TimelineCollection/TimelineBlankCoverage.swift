import CoreGraphics
import Foundation

/// How much of the visible transcript has no drawn row under it.
///
/// `timeline.blank` (2026-12-03): the reader saw a blank band on open /
/// refresh (b1933 screenshot: ↓ pill, nothing under the last message) and no
/// probe caught it. The geometry is pure so it can be tested: given the band
/// of the content the viewport shows and the frames of the cells that are on
/// screen, return the uncovered length and the largest hole.
nonisolated enum TimelineBlankCoverage {
    struct Hole: Equatable {
        /// Total uncovered length inside the visible band.
        var total: CGFloat
        /// The largest single hole and where it starts (content coordinates).
        var largest: CGFloat
        var largestStart: CGFloat
    }

    /// Holes shorter than this are row spacing, insets or rounding.
    static let minimumHole: CGFloat = 40
    /// A hole must persist this long to count as blank (one or two frames of
    /// a cell being dequeued are normal).
    static let minimumDuration: CFTimeInterval = 0.2

    /// - Parameters:
    ///   - visibleMinY/visibleMaxY: the content band the viewport shows,
    ///     already clipped to the content (insets excluded).
    ///   - covered: minY/maxY of every drawn cell (any order, may overlap).
    static func hole(visibleMinY: CGFloat, visibleMaxY: CGFloat,
                     covered: [(minY: CGFloat, maxY: CGFloat)]) -> Hole {
        guard visibleMaxY - visibleMinY > 0.5 else {
            return Hole(total: 0, largest: 0, largestStart: visibleMinY)
        }
        let spans = covered
            .map { (max($0.minY, visibleMinY), min($0.maxY, visibleMaxY)) }
            .filter { $0.1 > $0.0 }
            .sorted { $0.0 < $1.0 }
        var cursor = visibleMinY
        var total: CGFloat = 0
        var largest: CGFloat = 0
        var largestStart = visibleMinY
        func gap(to end: CGFloat) {
            let length = end - cursor
            guard length > 0 else { return }
            total += length
            if length > largest { largest = length; largestStart = cursor }
        }
        for span in spans {
            gap(to: span.0)
            cursor = max(cursor, span.1)
        }
        gap(to: visibleMaxY)
        return Hole(total: total, largest: largest, largestStart: largestStart)
    }
}
