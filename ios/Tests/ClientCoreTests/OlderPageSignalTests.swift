import Testing
@testable import ClientCore

/// The history page's arrival signal.
///
/// b2050 device 2026-12-06: an empty older page (`rows=0 hasMore=0`) pinned
/// the paging cycle until its 15 s bound and swallowed 14 status-bar taps.
/// The first fix reported "the window changed", which a live row appended at
/// the newer edge also satisfies — the same pin would come back during a
/// streaming turn. A history page only ever prepends, so the contract is the
/// first row, and nothing else.
@Suite struct OlderPageSignalTests {
    @Test func aPrependCounts() {
        #expect(OlderPageSignal.pageArrived(firstRowBefore: "old-first",
                                            firstRowAfter: "new-first"))
        // The first page of an empty window: nil -> a row is still a page.
        #expect(OlderPageSignal.pageArrived(firstRowBefore: nil,
                                            firstRowAfter: "first"))
    }

    @Test func anUnchangedFirstRowIsNotAPage() {
        // An empty page during a streaming turn: rows may have been appended
        // at the newer edge, but the first row — the prepend's edge — did
        // not move.
        #expect(!OlderPageSignal.pageArrived(firstRowBefore: "first",
                                             firstRowAfter: "first"))
        #expect(!OlderPageSignal.pageArrived(firstRowBefore: nil,
                                             firstRowAfter: nil))
    }
}
