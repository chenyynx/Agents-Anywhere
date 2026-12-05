import Foundation

/// The reloads `TimelineCollectionController` ran in one main-queue turn,
/// folded into one `timeline.reload.cost` line.
///
/// The controller's own fields (`refreshMs`, `buildMs`, `applyMs`, `items`,
/// `changed`, `reused`, `hidden`, `parked`, `noop`) stay the **first**
/// reload's, so `totalMs`/`turnMs` keep measuring from the turn's first
/// reload. Later reloads add their wall time to `moreMs`.
///
/// The adapter's stage split (`r.*`) comes from **the reload that refreshed
/// the most rows** (ties: the most expensive one). b2036 showed why: a
/// cached session open reloads first on the empty pane (`r.rows 0`) and
/// then builds all 3,000 rows in the same turn; keeping the first reload's
/// split reported `r.groupMs 0.0` for a turn whose `moreMs` was 39–130 ms.
/// `r.from` names that reload (1-based), and `reloadRows` / `reloadMs` list
/// every reload of the turn in order (`-` for one that ran no refresh), so
/// a line says which reload its stages belong to.
///
/// The controller's apply split (`a.*`, keys of the `apply` argument) comes
/// from the reload whose apply cost the most (`apply["ms"]`); `a.from` names
/// it when the turn had more than one reload.
nonisolated struct TimelineReloadCostTurn {
    /// At most this many reloads are listed in `reloadRows` / `reloadMs`.
    static let trailLimit = 8

    private let first: [String: String]
    private var stages: [String: String]?
    private var stagesIndex = 0
    private var stagesRows = -1
    private var stagesMilliseconds = -1.0
    private var applySplit: [String: String]?
    private var applyIndex = 0
    private var applyMilliseconds = -1.0
    private var moreMilliseconds = 0.0
    private var rowsTrail: [String] = []
    private var millisecondsTrail: [String] = []
    private(set) var count = 0

    /// - Parameters:
    ///   - fields: the controller's split of this reload (no `r.` keys).
    ///   - stages: the adapter's split of the refresh this reload ran (keys
    ///     without the `r.` prefix, `rows` among them), nil when none ran.
    ///   - milliseconds: this reload's wall time, start to applied.
    ///   - apply: the controller's split of this reload's apply (keys
    ///     without the `a.` prefix, `ms` among them), nil when it parked or
    ///     did not apply.
    init(fields: [String: String], stages: [String: String]?, milliseconds: Double,
         apply: [String: String]? = nil) {
        first = fields
        record(stages: stages, milliseconds: milliseconds, apply: apply)
    }

    mutating func add(fields: [String: String], stages: [String: String]?, milliseconds: Double,
                      apply: [String: String]? = nil) {
        moreMilliseconds += milliseconds
        record(stages: stages, milliseconds: milliseconds, apply: apply)
    }

    /// The line's detail, before the turn's end adds `turnMs` / `totalMs`.
    var detail: [String: String] {
        var detail = first
        if let stages {
            for (name, value) in stages { detail["r." + name] = value }
        }
        if let applySplit {
            for (name, value) in applySplit { detail["a." + name] = value }
        }
        guard count > 1 else { return detail }
        detail["reloads"] = String(count)
        detail["moreMs"] = String(format: "%.1f", moreMilliseconds)
        if stages != nil { detail["r.from"] = String(stagesIndex + 1) }
        if applySplit != nil { detail["a.from"] = String(applyIndex + 1) }
        var rows = rowsTrail.joined(separator: ",")
        var times = millisecondsTrail.joined(separator: ",")
        if count > Self.trailLimit {
            rows += ",…"
            times += ",…"
        }
        detail["reloadRows"] = rows
        detail["reloadMs"] = times
        return detail
    }

    private mutating func record(stages candidate: [String: String]?, milliseconds: Double,
                                 apply: [String: String]?) {
        let index = count
        count += 1
        if let apply {
            let applyCost = apply["ms"].flatMap { Double($0) } ?? 0
            if applySplit == nil || applyCost > applyMilliseconds {
                applySplit = apply
                applyIndex = index
                applyMilliseconds = applyCost
            }
        }
        let rows = candidate.flatMap { $0["rows"] }.flatMap { Int($0) }
        if index < Self.trailLimit {
            rowsTrail.append(candidate == nil ? "-" : (rows.map { String($0) } ?? "?"))
            millisecondsTrail.append(String(format: "%.1f", milliseconds))
        }
        guard let candidate else { return }
        let candidateRows = rows ?? 0
        let wins = stages == nil
            || candidateRows > stagesRows
            || (candidateRows == stagesRows && milliseconds > stagesMilliseconds)
        guard wins else { return }
        stages = candidate
        stagesIndex = index
        stagesRows = candidateRows
        stagesMilliseconds = milliseconds
    }
}
