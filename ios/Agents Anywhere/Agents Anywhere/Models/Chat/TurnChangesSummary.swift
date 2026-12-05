import Foundation

/// One-line kill switch for the composer band and its Changes sheet. The
/// connector keeps publishing `lineStat` (harmless, ignored by non-readers);
/// flipping this back to false restores the pre-feature page exactly.
nonisolated enum TurnSummaryFeature {
    static let enabled = true
}

/// One settled turn's diff contribution, aggregated the way the official app
/// aggregates `DiffStatContribution`: one value per file-changing call,
/// failed calls and Write-updates skipped, unknown calls marked so the band
/// never prints a partial sum as if it were the turn's total.
nonisolated struct TurnDiffStat: Equatable, Sendable {
    let added: Int
    let removed: Int
    let fileCount: Int
    let uncountedFiles: Int
    /// The turn these numbers summarize. The Changes sheet opened from the
    /// band reads "本轮编辑" for exactly this turn, so the page never shows
    /// a different turn than the band did (a background agent's late child
    /// rows can make an older turn the server's newest).
    var turnId: V2TurnID? = nil

    var hasCounts: Bool { added > 0 || removed > 0 }
    /// False when at least one file-changing call could not be counted; the
    /// band then shows no numbers rather than a total that looks exact.
    var isComplete: Bool { uncountedFiles == 0 }
}

/// Whether the latest turn is proven settled. Kept separate from the scan so
/// the gate can be unit-tested without a chat model.
nonisolated enum TurnSummaryGate {
    /// Whether the latest turn may be presented as settled.
    ///
    /// `isWorking` is a client *operation* flag (send ack, option write), not
    /// "the agent's turn is running"; `isRunning` is the runtime fact. A state
    /// that is not fresh may still seal when its `updatedSeq` covers the
    /// newest row (the same coverage rule the turn footer uses); a window that
    /// knows it is behind (`hasNewerItems`) never seals.
    /// The session metadata names the last ended turn. A match with the
    /// newest row's turn is durable proof, independent of the runtime state
    /// read. A running/newer window still vetoes it.
    static func isDeclaredEnded(
        latestTurnId: V2TurnID?,
        newestTurnId: V2TurnID?,
        isRunning: Bool,
        hasNewerItems: Bool
    ) -> Bool {
        guard !isRunning, !hasNewerItems else { return false }
        guard let latestTurnId, let newestTurnId else { return false }
        return latestTurnId == newestTurnId
    }

    /// The user's own send retires the previous turn's band at the tap
    /// (pp 2026-12-06): before this the band waited for the runtime to report
    /// the new turn running, so it — and the 52 pt row it reserves — left
    /// only when the working row appeared, a second jump after the send's
    /// own. A non-steer send that is still sending or accepted, or the reply
    /// wait it opens (`awaitingReplyID`, cleared when the agent starts, a
    /// reply lands, or the write fails), holds the band off. Once the runtime
    /// reports the turn running, `isRunning` takes over with no gap; a failed
    /// or withdrawn send releases it, and the previous turn's band returns.
    static func isHeldBySend(submitting: Bool, awaitingReply: Bool) -> Bool {
        submitting || awaitingReply
    }

    static func isSettled(
        isRunning: Bool,
        hasNewerItems: Bool,
        stateExists: Bool,
        isFresh: Bool,
        stateUpdatedSeq: Int,
        newestRowSeq: Int
    ) -> Bool {
        guard !isRunning, !hasNewerItems, stateExists else { return false }
        return isFresh || stateUpdatedSeq >= newestRowSeq
    }
}

/// Reads the latest settled turn out of the timeline window.
///
/// The connector stamps `lineStat` on every `file_change` row it understands.
/// A row without one means either an older connector (no row has it → no
/// band) or a runtime gap inside a new session (some rows have it → the turn
/// is reported incomplete instead of silently undercounted).
nonisolated enum TurnChangesSummary {
    @MainActor
    static func stat(in rows: [ChatTimelineRowModel],
                     latestTurnId: V2TurnID?,
                     isSettled: Bool) -> TurnDiffStat? {
        var scan = Scan(latestTurnId: latestTurnId, isSettled: isSettled)
        for row in rows { scan.consume(row.snapshot) }
        return scan.finish()
    }

    static func stat(in items: [V2TimelineItem],
                     latestTurnId: V2TurnID?,
                     isSettled: Bool) -> TurnDiffStat? {
        var scan = Scan(latestTurnId: latestTurnId, isSettled: isSettled)
        for item in items { scan.consume(item) }
        return scan.finish()
    }

    private struct Candidate {
        let turnId: V2TurnID?
        let item: V2TimelineItem
    }

    private struct Scan {
        let latestTurnId: V2TurnID?
        let isSettled: Bool
        /// The turn of the newest row the window carries. The platform strips
        /// turn.start/turn.end from timeline windows, so this — not a boundary
        /// row — is how a runtime whose session metadata has no
        /// `latestTurnId` (DSH's `session.turnEnded` carries no id) still gets
        /// a scope. Rows are ordered, so the last non-nil id is the newest.
        private var newestTurnId: V2TurnID?
        private var candidates: [Candidate] = []
        private var sawLineStat = false

        init(latestTurnId: V2TurnID?, isSettled: Bool) {
            self.latestTurnId = latestTurnId
            self.isSettled = isSettled
        }

        mutating func consume(_ item: V2TimelineItem) {
            if let turnId = item.turnId, !turnId.isEmpty {
                newestTurnId = turnId
            }
            guard item.content.raw["kind"]?.stringValue == "file_change" else {
                return
            }
            if lineStat(item) != nil {
                sawLineStat = true
            }
            candidates.append(Candidate(turnId: item.turnId, item: item))
        }

        func finish() -> TurnDiffStat? {
            guard isSettled, sawLineStat, !candidates.isEmpty else {
                return nil
            }
            // Prefer the window's newest turn over the session metadata: the
            // metadata can be one turn behind after an offline reconnect, and
            // showing that older turn's numbers as "this turn" is worse than
            // waiting one flush.
            guard let target = newestTurnId ?? latestTurnId else { return nil }
            let bucket = candidates.filter { $0.turnId == target }
            guard !bucket.isEmpty else { return nil }

            var added = 0
            var removed = 0
            var uncounted = 0
            var files: Set<String> = []

            for candidate in bucket {
                let item = candidate.item
                switch item.status {
                case .running, .pending, .waitingApproval, .unknown:
                    // The turn has not settled; showing now would freeze a
                    // number that is about to change.
                    return nil
                case .failed, .hidden:
                    continue
                case .done:
                    break
                case .cancelled, .interrupted:
                    collectFiles(item, into: &files)
                    uncounted += 1
                    continue
                }

                let stat = lineStat(item)
                collectFiles(item, into: &files)
                if stat?["skipped"]?.boolValue == true {
                    // Official `fileWriteKind == update` / failed-call skip:
                    // the file changed, but this call contributes no lines.
                    continue
                }
                if stat?["uncounted"]?.boolValue == true {
                    uncounted += 1
                    continue
                }
                let add = stat?["addedLineCount"]?.intValue
                    ?? stat?["added"]?.intValue
                let del = stat?["removedLineCount"]?.intValue
                    ?? stat?["removed"]?.intValue
                guard let add, let del else {
                    uncounted += 1
                    continue
                }
                added += max(0, add)
                removed += max(0, del)
            }

            guard !files.isEmpty else { return nil }
            let result = TurnDiffStat(added: added, removed: removed,
                                      fileCount: files.count,
                                      uncountedFiles: uncounted,
                                      turnId: target)
            if result.isComplete && !result.hasCounts { return nil }
            return result
        }

        /// The connector's normalized contribution, on the content itself or
        /// in the tool `output` object (the shape older readers used).
        private func lineStat(_ item: V2TimelineItem) -> [String: JSONValue]? {
            let content = item.content.raw
            return content["lineStat"]?.objectValue
                ?? content["output"]?["lineStat"]?.objectValue
        }

        private func collectFiles(_ item: V2TimelineItem,
                                  into files: inout Set<String>) {
            let content = item.content.raw
            var found = false
            if let path = content["path"]?.stringValue, !path.isEmpty {
                files.insert(path)
                found = true
            }
            for change in content["changes"]?.arrayValue ?? [] {
                if let path = change["path"]?.stringValue, !path.isEmpty {
                    files.insert(path)
                    found = true
                }
            }
            if !found { files.insert(item.id) }
        }
    }
}

extension SessionChatModel {
    /// The composer band's data.
    ///
    /// The settlement gate runs *before* the `flushRevision` read on purpose:
    /// a running turn never shows the band, so the chat page must not take a
    /// dependency on every streaming flush just to keep hiding it. Once the
    /// turn settles, the flush dependency is what lets the band appear when
    /// the last row turns `done` — and by then flushes are rare.
    var turnDiffStat: TurnDiffStat? {
        guard TurnSummaryFeature.enabled else { return nil }
        let submitting = session.pendingMessages.contains {
            ($0.delivery == .sending || $0.delivery == .accepted) && !$0.isSteer
        }
        guard !TurnSummaryGate.isHeldBySend(
            submitting: submitting,
            awaitingReply: session.awaitingReplyID != nil
        ) else { return nil }
        let state = session.runtime.state
        // Child rows of a background agent keep streaming after the main turn
        // ends; the footer's coverage rule excludes them, and this gate must
        // too or the band would stay hidden on every background-agent session.
        let newestMainSeq = timeline.rows.last {
            SubAgentProgress.parentItemID($0.snapshot) == nil
        }?.snapshot.updatedSeq ?? 0
        // The session metadata is written only when a turn ends. If its id
        // matches the newest row's turn, the turn is settled even before the
        // runtime state read returns; a cached open can lay the band out in
        // the first paint instead of waiting for that read.
        let latestTurnId = session.metadata?.latestTurnId
        let newestTurnId = timeline.rows.last {
            $0.snapshot.turnId != nil
        }?.snapshot.turnId
        let declaredEnded = TurnSummaryGate.isDeclaredEnded(
            latestTurnId: latestTurnId,
            newestTurnId: newestTurnId,
            isRunning: isRunning,
            hasNewerItems: session.hasNewerItems
        )
        let settled = declaredEnded || TurnSummaryGate.isSettled(
            isRunning: isRunning,
            hasNewerItems: session.hasNewerItems,
            stateExists: state != nil,
            isFresh: session.runtime.isFresh,
            stateUpdatedSeq: state?.updatedSeq ?? 0,
            newestRowSeq: newestMainSeq
        )
        guard settled else { return nil }
        _ = timeline.flushRevision
        return TurnChangesSummary.stat(in: timeline.rows,
                                       latestTurnId: latestTurnId,
                                       isSettled: true)
    }
}
