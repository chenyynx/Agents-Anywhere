import Foundation

/// Whether a history read actually brought a page.
///
/// The window's row *count* is not a usable signal: a live row appended at
/// the newer edge while the read was in flight moves it too, and then an
/// empty older page reads as "arrived" and its paging cycle pins until the
/// controller's 15 s bound — the b2050 shape again, this time during a
/// streaming turn (red-team review 2026-12-06). A history page only ever
/// prepends, so a changed first row is the page's signature.
nonisolated enum OlderPageSignal {
    static func pageArrived(firstRowBefore: V2TimelineItemID?,
                            firstRowAfter: V2TimelineItemID?) -> Bool {
        firstRowBefore != firstRowAfter
    }
}
