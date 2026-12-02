import Foundation
import Testing
@testable import ClientCore

/// b1926: a reopened, already-known session draws its settled header (ring +
/// plain title) from the first frame instead of the new-session look.
@Suite struct ChatHeaderImmediateSessionStateTests {
    @Test func holdOnlyForAKnownCachedSession() {
        #expect(ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: true, opensFromCachedSnapshot: true,
            isLocalCreation: false, hasLastKnownRuntimeState: true))
        // Switch off restores the immediate glow.
        #expect(!ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: false, opensFromCachedSnapshot: true,
            isLocalCreation: false, hasLastKnownRuntimeState: true))
        // A cold load has nothing settled to show.
        #expect(!ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: true, opensFromCachedSnapshot: false,
            isLocalCreation: false, hasLastKnownRuntimeState: true))
        // A local creation is a new session.
        #expect(!ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: true, opensFromCachedSnapshot: true,
            isLocalCreation: true, hasLastKnownRuntimeState: true))
        // No last-known runtime state: nothing to hold.
        #expect(!ChatHeaderImmediateSessionState.holdsSettledHeaderAtOpen(
            enabled: true, opensFromCachedSnapshot: true,
            isLocalCreation: false, hasLastKnownRuntimeState: false))
        #expect(ChatHeaderImmediateSessionState.openingGrace > 1.1)
    }

    @Test func contextMemoKeepsTheNewestReadingPerSessionBounded() {
        let memo = ChatHeaderContextMemo(capacity: 2)
        let a = usage(100)
        let b = usage(200)
        #expect(memo.lastKnown(for: "s1") == nil)
        memo.remember(a, for: "s1")
        #expect(memo.lastKnown(for: "s1") == a)
        memo.remember(b, for: "s1")
        #expect(memo.lastKnown(for: "s1") == b)
        memo.remember(a, for: "s2")
        memo.remember(a, for: "s3")
        // Capacity 2: the oldest session is evicted.
        #expect(memo.lastKnown(for: "s1") == nil)
        #expect(memo.lastKnown(for: "s2") == a)
        #expect(memo.lastKnown(for: "s3") == a)
    }

    private func usage(_ tokens: Int) -> V2ContextUsage {
        V2ContextUsage(runtime: "runtime", totalTokens: tokens, model: nil,
                       maxTokens: 1000, percentage: Double(tokens) / 10,
                       detail: "estimate", source: "timeline.estimate")
    }
}
