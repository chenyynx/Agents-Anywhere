import Foundation
import Testing
@testable import ClientCore

/// A cold launch after a kill keeps the working state the reader left.
///
/// `V2SessionRuntimeModel.lostFreshnessAt` lives only in memory: a background
/// return keeps it, a killed app does not. b2052 device 2026-12-06 10:32
/// relaunched mid-turn — the cached snapshot applied `to=running fresh=0` at
/// 10:32:45.236, but `wasFreshRecently` was false, `isAwaitingReply` stayed
/// false, and the first `timeline.working.row has=1` only came at 10:32:47.526
/// when the live read landed. The persisted marker restores the same window a
/// background return has.
@Suite @MainActor struct ColdLaunchWorkingStateTests {
    @Test func aColdLaunchInsideTheWindowKeepsTheLastKnownState() throws {
        let data = try sessionData(.running, fresh: false, sessionID: "sess-cold-launch-keep")
        RuntimeFreshnessMemo.markFresh(data.session.id, at: Date())
        let runtime = V2SessionRuntimeModel()
        #expect(!runtime.wasFreshRecently)
        runtime.update(data, connection: .inactive)
        #expect(runtime.wasFreshRecently)
        #expect(runtime.state?.status == .running)
    }

    @Test func aColdLaunchAfterTheWindowShowsNoWorkingState() throws {
        let data = try sessionData(.running, fresh: false, sessionID: "sess-cold-launch-stale")
        RuntimeFreshnessMemo.markFresh(data.session.id, at: Date().addingTimeInterval(-31 * 60))
        let runtime = V2SessionRuntimeModel()
        runtime.update(data, connection: .inactive)
        #expect(!runtime.wasFreshRecently)
    }

    @Test func freshFactsKeepTheMarkerCurrent() throws {
        let data = try sessionData(.running, fresh: true, sessionID: "sess-cold-launch-fresh")
        let runtime = V2SessionRuntimeModel()
        runtime.update(data, connection: .connected)
        // Not just "some value exists": the defaults outlive the process, so
        // a nil check passes on a stale entry even when the fresh apply wrote
        // nothing (red-team review 2026-12-06). The timestamp must be *now*.
        let last = try #require(RuntimeFreshnessMemo.lastFresh(data.session.id))
        #expect(abs(last.timeIntervalSinceNow) < 5)
    }

    /// Snapshot payload with the status and session id swapped, so the
    /// projection keeps the fixture's capabilities and timeline. Distinct ids
    /// keep the on-disk marker of one test out of another.
    private func sessionData(_ status: V2RuntimeStatus, fresh: Bool,
                             sessionID: String) throws -> V2SessionData {
        var object = try fixtureObject("snapshot")
        var state = object["state"] as! [String: Any]
        state["status"] = status.rawValue
        object["state"] = state
        var session = object["session"] as! [String: Any]
        session["id"] = sessionID
        object["session"] = session
        var data = V2SessionData(snapshot: try decode(object))
        data.liveStateIsFresh = fresh
        return data
    }
}
