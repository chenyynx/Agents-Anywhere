import Foundation
import Testing
@testable import ClientCore

@Suite struct TurnChangesSummaryTests {
    private func item(_ id: String,
                      _ type: String,
                      status: String = "done",
                      order: Int,
                      turn: String? = nil,
                      content: [String: Any]) throws -> V2TimelineItem {
        var value = try itemObject(id: id, order: order)
        value["type"] = type
        value["status"] = status
        value["content"] = content
        value["source"] = turn.map { ["turnId": $0] } ?? [:]
        return try decode(value)
    }

    @Test func settledTurnSumsCountsAndSkipsWriteUpdates() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", "tool", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 3, "removedLineCount": 1]]),
            try item("write", "tool", order: 3, turn: "t1",
                     content: ["kind": "file_change", "path": "/b.swift",
                               "lineStat": ["skipped": true],
                               "changes": [["path": "/b.swift", "action": "update"]]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat == TurnDiffStat(added: 3, removed: 1, fileCount: 2, uncountedFiles: 0,
                                    turnId: "t1"))
    }

    @Test func aRunningTurnPartiallyCountedIsNotShown() throws {
        // Production shape: a done Edit from the current turn, then a new
        // running row. `isWorking` is false throughout the turn, so only the
        // runtime gate (`isRunning`) may withhold the band.
        let items = [
            try item("edit", "tool", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 3, "removedLineCount": 1]]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: false) == nil)
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: true)
                == TurnDiffStat(added: 3, removed: 1, fileCount: 1, uncountedFiles: 0,
                               turnId: "t1"))
    }

    @Test func aDeclaredTurnEndNeedsNoRuntimeState() {
        #expect(TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: false, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t2",
            isRunning: false, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: true, hasNewerItems: false))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: "t1", newestTurnId: "t1",
            isRunning: false, hasNewerItems: true))
        #expect(!TurnSummaryGate.isDeclaredEnded(
            latestTurnId: nil, newestTurnId: "t1",
            isRunning: false, hasNewerItems: false))
    }

    @Test func aSendHoldsTheBandUntilTheTurnRuns() {
        let idle = TurnSummaryGate.isHeldBySend(submitting: false, awaitingReply: false)
        let sending = TurnSummaryGate.isHeldBySend(submitting: true, awaitingReply: true)
        let acceptedNoEcho = TurnSummaryGate.isHeldBySend(submitting: true, awaitingReply: false)
        let echoedNotRunning = TurnSummaryGate.isHeldBySend(submitting: false, awaitingReply: true)
        #expect(!idle)
        #expect(sending)
        #expect(acceptedNoEcho)
        #expect(echoedNotRunning)
    }

    @Test func settlementGateRequiresTheRuntimeNotToBeRunning() {
        #expect(!TurnSummaryGate.isSettled(isRunning: true, hasNewerItems: false,
                                           stateExists: true, isFresh: true,
                                           stateUpdatedSeq: 10, newestRowSeq: 5))
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: true,
                                           stateExists: true, isFresh: true,
                                           stateUpdatedSeq: 10, newestRowSeq: 5))
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                           stateExists: false, isFresh: false,
                                           stateUpdatedSeq: 0, newestRowSeq: 5))
        // A stale state seals only when it was written after the newest row.
        #expect(!TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                           stateExists: true, isFresh: false,
                                           stateUpdatedSeq: 4, newestRowSeq: 5))
        #expect(TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                          stateExists: true, isFresh: false,
                                          stateUpdatedSeq: 5, newestRowSeq: 5))
        #expect(TurnSummaryGate.isSettled(isRunning: false, hasNewerItems: false,
                                          stateExists: true, isFresh: true,
                                          stateUpdatedSeq: 1, newestRowSeq: 5))
    }

    @Test func aNewerTurnWithNoFileChangesHides() throws {
        let items = [
            try item("old-edit", "tool", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 0]]),
            try item("new-message", "message", order: 2, turn: "t2",
                     content: ["text": "new turn"]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true) == nil)
    }

    @Test func uncountedFilesMakeTheTurnIncomplete() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", "tool", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 0]]),
            try item("unknown", "tool", order: 3, turn: "t1",
                     content: ["kind": "file_change", "path": "/b.swift",
                               "lineStat": ["uncounted": true]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat?.isComplete == false)
        #expect(stat?.uncountedFiles == 1)
        #expect(stat?.added == 2)
    }

    @Test func aConnectorWithoutLineStatShowsNoBand() throws {
        let items = [
            try item("start", "turn.start", order: 1, turn: "t1",
                     content: ["kind": "turn_start"]),
            try item("edit", "tool", order: 2, turn: "t1",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "changes": [["path": "/a.swift", "action": "update"]]]),
            try item("end", "turn.end", order: 4, turn: "t1",
                     content: ["kind": "turn_end"]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true) == nil)
    }

    /// Every runtime that emits diff stats declares a turn id: Claude and
    /// Codex on the source, DSH from 2.5.0 on (projection v5). Without one the rows cannot be
    /// scoped, and showing another turn's numbers would be worse than hiding.
    @Test func rowsWithoutTurnIdsShowNoBand() throws {
        let items = [
            try item("edit", "tool", order: 1,
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 1]]),
        ]
        #expect(TurnChangesSummary.stat(in: items, latestTurnId: nil, isSettled: true) == nil)
    }

    @Test func theNewestTurnWinsOverStaleSessionMetadata() throws {
        let items = [
            try item("old-edit", "tool", order: 1, turn: "t1",
                     content: ["kind": "file_change", "path": "/old.swift",
                               "lineStat": ["addedLineCount": 99, "removedLineCount": 0]]),
            try item("new-edit", "tool", order: 2, turn: "t2",
                     content: ["kind": "file_change", "path": "/a.swift",
                               "lineStat": ["addedLineCount": 2, "removedLineCount": 1]]),
        ]
        let stat = TurnChangesSummary.stat(in: items, latestTurnId: "t1", isSettled: true)
        #expect(stat == TurnDiffStat(added: 2, removed: 1, fileCount: 1, uncountedFiles: 0,
                                    turnId: "t2"))
        // The band carries its turn into the Changes sheet, which reads
        // "本轮编辑" for exactly this id.
        #expect(stat?.turnId == "t2")
    }
}

    /// The client has no fallback that invents a turn id: a row whose source
    /// lacks `turnId` is not folded into `latestTurnId`'s bucket. Codex used to
    /// hit this whenever its serializer dropped the id.
    @Test func aRowWithoutTurnIdNeverJoinsTheLatestTurn() throws {
        var value = try itemObject(id: "edit", order: 1)
        value["type"] = "tool"
        value["status"] = "done"
        value["content"] = ["kind": "file_change", "path": "/a.swift",
                            "lineStat": ["addedLineCount": 2, "removedLineCount": 0]]
        value["source"] = [:]
        let row = try decode(value, as: V2TimelineItem.self)
        #expect(TurnChangesSummary.stat(in: [row], latestTurnId: "t1", isSettled: true) == nil)
    }
