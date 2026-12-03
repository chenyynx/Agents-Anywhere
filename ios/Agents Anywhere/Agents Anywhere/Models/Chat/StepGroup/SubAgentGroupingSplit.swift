import Foundation

/// Why a SubAgent transcript's step run broke into more than one step group
/// (diag 2026-12-04: 「子代理详情页碎成小组」, also with a single SubAgent).
///
/// `TimelineChatGrouping.units` only ends a step run on four things: a
/// declared turn change, a message row, a non-step standalone row, or an
/// answered AskUserQuestion. Production child rows for the reported cards
/// carry none of those between steps (no `source.turnId`, reasoning/tool
/// alternating), so a split on device means the rows fed to the panel differ
/// from the stored ones. This names, for every step group after the first,
/// what ended the run before it, so one `subagent.units` line settles which.
nonisolated enum SubAgentGroupingSplit {
    struct Report: Equatable {
        var stepGroups: Int
        var messages: Int
        var standalones: Int
        /// One entry per step group after the first, in order.
        var reasons: [String]
    }

    static func report(units: [TimelineChatUnit],
                       items: [V2TimelineItem]) -> Report {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var result = Report(stepGroups: 0, messages: 0, standalones: 0, reasons: [])
        var previous: TimelineChatUnit?
        for unit in units {
            switch unit {
            case let .stepGroup(_, rowIDs):
                result.stepGroups += 1
                if result.stepGroups > 1, let previous {
                    result.reasons.append(reason(before: rowIDs.first,
                                                 previous: previous, byID: byID))
                }
            case .message: result.messages += 1
            case .standalone: result.standalones += 1
            }
            previous = unit
        }
        return result
    }

    private static func reason(before firstRowID: String?,
                               previous: TimelineChatUnit,
                               byID: [String: V2TimelineItem]) -> String {
        switch previous {
        case let .message(_, rowIDs):
            let row = rowIDs.last.flatMap { byID[$0] }
            return "msg:\(row?.role?.rawValue ?? "?")"
        case let .standalone(rowID):
            let row = byID[rowID]
            let kind = row?.raw["content"]?["kind"]?.stringValue ?? "-"
            return "row:\(row?.type.rawValue ?? "?")/\(kind)"
        case let .stepGroup(_, rowIDs):
            // Two step groups back to back: only a declared turn change splits
            // them (or an Agent card boundary).
            let last = rowIDs.last.flatMap { byID[$0] }
            let next = firstRowID.flatMap { byID[$0] }
            let parentBefore = last?.raw["content"]?["parentItemId"]?.stringValue
            let parentAfter = next?.raw["content"]?["parentItemId"]?.stringValue
            if let parentBefore, let parentAfter, parentBefore != parentAfter {
                return "parent:\(short(parentBefore))>\(short(parentAfter))"
            }
            let before = last?.turnId ?? "nil"
            let after = next?.turnId ?? "nil"
            return "turn:\(short(before))>\(short(after))"
        }
    }

    private static func short(_ id: String) -> String {
        id.count <= 12 ? id : String(id.suffix(8))
    }

    /// Compact single-line form for the diagnostics detail (first 12 reasons
    /// plus a count of each distinct reason).
    static func detail(_ report: Report, rows: Int) -> [String: String] {
        var counts: [String: Int] = [:]
        for reason in report.reasons {
            let key = reason.hasPrefix("turn:") ? "turn"
                : reason.hasPrefix("parent:") ? "parent" : reason
            counts[key, default: 0] += 1
        }
        return [
            "rows": String(rows),
            "groups": String(report.stepGroups),
            "msgs": String(report.messages),
            "solo": String(report.standalones),
            "why": counts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }
                .joined(separator: ","),
            "first": report.reasons.prefix(12).joined(separator: " "),
        ]
    }
}

extension SubAgentGroupingSplit {
    /// Records `subagent.units` when a card's transcript holds more than one
    /// step group. The log's own dedupe keeps a re-rendering body to one line
    /// per distinct shape. Returns the report so a caller can bind it with
    /// `let _ =` inside a view builder.
    @discardableResult
    static func noteIfSplit(units: [TimelineChatUnit], items: [V2TimelineItem],
                            cardID: String, sessionID: String?) -> Report {
        let found = Self.report(units: units, items: items)
        guard found.stepGroups > 1 else { return found }
        var fields = Self.detail(found, rows: items.count)
        fields["card"] = String(cardID.suffix(12))
        ClientDiagnosticsLog.shared.record(kind: "subagent.units",
                                           sessionID: sessionID, detail: fields)
        return found
    }
}
