import Foundation
import QuartzCore
import UIKit

/// Device-side measurements for the SubAgent detail panel (pp 2026-12-04
/// 「子代理消息多了会卡」). Like `OutlineProbe`, but for the detail page: the
/// panel had no frame trail of its own, so a stutter there could only be
/// described, never read.
///
/// Once a second while a card's detail is on screen it writes
/// `subagent.frame`: fps, hitches (gaps over two 60 Hz frames), worstMs,
/// passes (transcript preparations, i.e. panel body passes that reached the
/// activity list), builds (passes that had to regroup), prepMs (total cost of
/// those preparations: window read, row resolution, grouping), winBuilds
/// (window reads that rebuilt), rows (the card's visible child rows) and
/// active (the card still runs). Hitches with passes high and builds low point at the
/// views, not the grouping; hitches with passes near zero point outside the
/// panel (the transcript behind the sheet). tlBody/tlUpdate/rowMoved (pp
/// 2026-12-04) count the main timeline's body passes and updates and the
/// held rows the server reordered inside the same second, so a hitch can be
/// pinned on the sheet or on the timeline behind it. Counts and timings only.
@MainActor
final class SubAgentPanelProbe: NSObject {
    static let shared = SubAgentPanelProbe()

    private var link: CADisplayLink?
    private var windowStart: CFTimeInterval = 0
    private var lastFrame: CFTimeInterval = 0
    private var openedAt: CFTimeInterval = 0
    private var frames = 0
    private var hitches = 0
    private var worstMs: Double = 0
    private var passes = 0
    private var builds = 0
    private var prepMs: Double = 0
    private var winBuilds = 0
    private var lastWindowBuilds: Int?
    private var lastWindowSeconds: Double = 0
    /// Bumped by every `begin`; a disappear carrying an older token belongs
    /// to a page the probe already left (a quick close and reopen of the
    /// same card would otherwise let the late disappear end the new window).
    private(set) var generation = 0
    private var rows = 0
    private var active = false
    private var sessionID: String?
    private var cardID: String?
    private var isOpen = false
    private var counterBase = ShellUpdateCounter.Snapshot()
    private var movedBase = 0

    private override init() { super.init() }

    @discardableResult
    func begin(sessionID: String?, cardID: String) -> Int {
        guard ClientDiagnosticsLog.shared.isEnabled else { return generation }
        if isOpen, self.cardID == cardID { return generation }
        end()
        generation &+= 1
        lastWindowBuilds = nil
        self.sessionID = sessionID
        self.cardID = cardID
        isOpen = true
        openedAt = CACurrentMediaTime()
        windowStart = openedAt
        lastFrame = 0
        reset()
        record(kind: "subagent.open", detail: ["card": String(cardID.suffix(12))], force: false)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        return generation
    }

    /// Ends the window opened by `begin` (its token); a late disappear from
    /// a page the probe already left is ignored. Nothing is written once
    /// diagnostics were turned off meanwhile (the display link still stops).
    /// `cardID` guards a pushed detail's parent page disappearing late.
    func end(cardID: String? = nil, generation token: Int? = nil) {
        guard isOpen else { return }
        if let cardID, cardID != self.cardID { return }
        if let token, token != generation { return }
        link?.invalidate()
        link = nil
        flushWindow(force: false)
        record(kind: "subagent.close",
               detail: ["openSec": String(format: "%.1f", CACurrentMediaTime() - openedAt),
                        "rows": String(rows)],
               force: false)
        isOpen = false
        sessionID = nil
        self.cardID = nil
    }

    /// One transcript preparation inside the panel body.
    func notePass(ms: Double, rebuilt: Bool, rows: Int, active: Bool) {
        guard isOpen else { return }
        passes += 1
        if rebuilt { builds += 1 }
        prepMs += ms
        self.rows = rows
        self.active = active
    }

    /// The whole preparation of one pass: `ms` for the row resolution, plus
    /// the window rebuild time the memo accrued since the last call (running
    /// totals in, deltas here).
    func notePrep(ms: Double, windowBuilds: Int, windowSeconds: Double) {
        guard isOpen else { return }
        var total = ms
        if let last = lastWindowBuilds {
            winBuilds += max(0, windowBuilds - last)
            total += max(0, windowSeconds - lastWindowSeconds) * 1000
        }
        lastWindowBuilds = windowBuilds
        lastWindowSeconds = windowSeconds
        prepMs += total
    }

    @objc private func tick(_ link: CADisplayLink) {
        // Diagnostics turned off while the page is open: stop the 120 Hz link.
        guard ClientDiagnosticsLog.shared.isEnabled else { end(); return }
        let now = link.timestamp
        if lastFrame > 0 {
            let ms = (now - lastFrame) * 1000
            frames += 1
            if ms > 33.4 { hitches += 1 }
            if ms > worstMs { worstMs = ms }
        }
        lastFrame = now
        if now - windowStart >= 1 {
            flushWindow(force: false)
            windowStart = now
        }
    }

    private func flushWindow(force: Bool) {
        // An empty window still restarts the counter baselines, so the next
        // line never carries this window's timeline updates or moves.
        guard frames > 0 || passes > 0 else { reset(); return }
        let seconds = max(0.001, CACurrentMediaTime() - windowStart)
        let counts = ShellUpdateCounter.snapshot()
        record(kind: "subagent.frame",
               detail: [
                   "fps": String(format: "%.0f", Double(frames) / seconds),
                   "hitches": String(hitches),
                   "worstMs": String(format: "%.0f", worstMs),
                   "passes": String(passes),
                   "builds": String(builds),
                   "prepMs": String(format: "%.1f", prepMs),
                   "winBuilds": String(winBuilds),
                   "rows": String(rows),
                   "tlBody": String(counts.timelineBody - counterBase.timelineBody),
                   "tlUpdate": String(counts.timelineUpdate - counterBase.timelineUpdate),
                   "rowMoved": String(TimelineMoveCounter.value - movedBase),
                   "active": active ? "1" : "0",
                   "openSec": String(format: "%.0f", CACurrentMediaTime() - openedAt),
               ],
               force: force)
        reset()
    }

    private func reset() {
        counterBase = ShellUpdateCounter.snapshot()
        movedBase = TimelineMoveCounter.value
        frames = 0
        hitches = 0
        worstMs = 0
        passes = 0
        builds = 0
        prepMs = 0
        winBuilds = 0
    }

    private func record(kind: String, detail: [String: String], force: Bool) {
        var detail = detail
        if let cardID { detail["card"] = String(cardID.suffix(12)) }
        ClientDiagnosticsLog.shared.record(kind: kind, sessionID: sessionID,
                                           detail: detail, dedupe: false, force: force)
    }
}
