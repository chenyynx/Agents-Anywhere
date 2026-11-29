import Combine
import SwiftUI
import UIKit

// Wiki 关系图谱：`graph-live.html` 的 1:1 SwiftUI 移植。
// 圆形节点、话题色、连线、尘埃环、力导向与全部动效都保持原型不动；
// 页面外壳（统计、图例、选中行）走 AA 的字体与纸物件颜色。
//
// TODO(graph): 演示版数据仍是原型里的生成器；接真数据时补 `init(data:)`
// 并删除本文件顶部的假话题/假名字。

// MARK: - 演示数据（接真数据后删除）

struct WikiGraphTopic {
    let name: String
    let rgb: (Double, Double, Double)
    let count: Int
    var color: Color { Color(.sRGB, red: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255) }
    func color(_ a: Double) -> Color { color.opacity(a) }
}

let wikiGraphTopics: [WikiGraphTopic] = [
    .init(name: "MOC 索引", rgb: (196, 64, 86), count: 312),
    .init(name: "零散信息", rgb: (226, 118, 92), count: 268),
    .init(name: "Agent 记忆", rgb: (230, 158, 94), count: 241),
    .init(name: "Projects", rgb: (204, 176, 86), count: 186),
    .init(name: "Raw 资料", rgb: (124, 176, 118), count: 402),
    .init(name: "关于我", rgb: (76, 164, 150), count: 97),
    .init(name: "阅读", rgb: (92, 140, 200), count: 355),
    .init(name: "旅行", rgb: (132, 118, 196), count: 148),
    .init(name: "其他", rgb: (198, 118, 168), count: 297),
]
private let coreNames: [[String]] = [
    ["MOC-数字花园索引", "环境档案", "补充材料", "长期记忆规则"], ["零散信息", "4409", "临时想法"], ["Agent-长期记忆", "用户偏好", "对话摘要"],
    ["AA 重设计", "Wiki 质感", "Creed 架构"], ["Raw-原始资料", "采访录音", "网页剪藏"], ["关于 Jin bung", "习惯", "目标"],
    ["卡夫卡", "读书笔记", "书单"], ["香港", "东京行程", "签证"], ["草稿", "杂项", "收集箱"],
]
private var hubColor: Color { Color(.sRGB, red: 150 / 255, green: 32 / 255, blue: 52 / 255) }
private let dustGray = (160.0, 156.0, 150.0)

/// 与原型同一个 Park–Miller 生成器（seed 11），布局完全一致。
private struct ParkMiller {
    var s: Double = 11
    mutating func next() -> Double { s = (s * 16807).truncatingRemainder(dividingBy: 2147483647); return s / 2147483647 }
    mutating func gauss() -> Double { var u = 0.0; for _ in 0..<4 { u += next() }; return (u - 2) / 2 }
}

// MARK: - Simulation

final class WikiGraphSim: ObservableObject {
    // nodes (struct-of-arrays for speed)
    var rx: [Double] = [], ry: [Double] = [], x: [Double] = [], y: [Double] = []
    var vx: [Double] = [], vy: [Double] = [], fx: [Double] = [], fy: [Double] = []
    var radius: [Double] = [], phase: [Double] = [], mass: [Double] = []
    var topic: [Int] = [], core: [Bool] = [], name: [String] = [], degree: [Int] = []
    // edges: kind 0 = inside a topic, 1 = bridge between topics, 2 = hub link
    var ea: [Int] = [], eb: [Int] = [], rest: [Double] = [], kind: [Int] = [], bend: [Double] = []
    var adjacency: [[Int]] = []
    // topic tints
    var spots: [(dx: Double, dy: Double, r: Double, topic: Int)] = []
    // dust ring
    var dA: [Double] = [], dR: [Double] = [], dSize: [Double] = [], dAlpha: [Double] = [], dPh: [Double] = [], dTopic: [Int] = []

    private(set) var hub = 0
    /// Nothing is selected on entry: the label only appears after a tap.
    @Published private(set) var selected: Int?

    // view state
    var rot = 0.0, spin = 0.018, panX = 0.0, panY = 0.0, t = 0.0
    /// Pinch zoom. The prototype is fixed-scale; zooming is an addition, never a
    /// replacement for the drag/inertia behaviour.
    @Published var zoom = 1.0
    var lastTime: Date?
    var reduceMotion = false { didSet { if reduceMotion { spin = 0 } } }
    enum Drag {
        case node(i: Int, x: Double, y: Double)
        /// Free, unbounded pan, like the source graph: the canvas has no edges,
        /// so the graph can be dragged partly or fully off screen at any zoom.
        case pan(px: Double, py: Double)
    }
    var drag: Drag?
    var demoClock: Double? = 0, demoStart: (Double, Double)?
    private var tapStart: CGPoint?
    private var tapMoved = false

    static let radius = 166.0

    init() {
        var R = ParkMiller()
        let spotsDef: [(Double, Double, Double, Int)] = [(0, 0, 56, 0), (-66, -84, 44, 1), (24, -98, 46, 2), (90, -52, 44, 3), (100, 38, 44, 4), (56, 100, 44, 5),
                                                          (-28, 108, 46, 6), (-100, 64, 42, 7), (-110, -16, 44, 8), (-42, -32, 40, 1), (40, 22, 40, 6), (-8, 54, 36, 2), (54, -18, 34, 7)]
        spots = spotsDef.map { (dx: $0.0, dy: $0.1, r: $0.2, topic: $0.3) }
        var groups: [[Int]] = []
        for (dx, dy, r, ci) in spotsDef {
            let n = Int((r * 1.9).rounded()), kv = 5 + Int(R.next() * 3), ang = R.next() * 6.28
            var verts: [(Double, Double)] = []
            for j in 0..<kv {
                let a = ang + Double(j) / Double(kv) * 6.28 + R.next() * 0.4
                verts.append((cos(a) * r * (0.7 + R.next() * 0.5), sin(a) * r * (0.7 + R.next() * 0.5)))
            }
            var ids: [Int] = []
            while ids.count < n {
                let px = (R.next() * 2 - 1) * r * 1.2, py = (R.next() * 2 - 1) * r * 1.2
                var inside = false, b = kv - 1
                for a in 0..<kv {
                    let (xi, yi) = verts[a], (xj, yj) = verts[b]
                    if (yi > py) != (yj > py), px < (xj - xi) * (py - yi) / (yj - yi) + xi { inside.toggle() }
                    b = a
                }
                guard inside else { continue }
                let i0 = ids.count, isCore = i0 < 3
                let nx = isCore ? dx + Double(i0 - 1) * 6 : dx + px
                let ny = isCore ? dy + Double(i0 % 2) * 5 - 2 : dy + py
                let d = hypot(nx - dx, ny - dy)
                let rr = isCore ? 2.3 - Double(i0) * 0.3 : (0.9 + R.next() * 0.65) * (1.15 - min(0.3, d / 170))
                let ph = R.next() * 6.28
                rx.append(nx); ry.append(ny); x.append(nx); y.append(ny); vx.append(0); vy.append(0)
                radius.append(rr); phase.append(ph); topic.append(ci); core.append(isCore); degree.append(0)
                name.append(isCore ? coreNames[ci][i0 % coreNames[ci].count] : "")
                ids.append(rx.count - 1)
            }
            // nearest-neighbour mesh (3 per note), deduplicated like the Page
            var seen = Set<Int>()
            for i in ids {
                let near = ids.map { j in (j, (rx[j] - rx[i]) * (rx[j] - rx[i]) + (ry[j] - ry[i]) * (ry[j] - ry[i])) }
                    .sorted { $0.1 < $1.1 }.dropFirst().prefix(3)
                for (j, d2) in near where i < j || !seen.contains(j * 100_000 + i) {
                    seen.insert(i * 100_000 + j)
                    addEdge(i, j, sqrt(d2), 0, 0)
                }
            }
            groups.append(ids)
        }
        for tIdx in 0..<170 {
            let a = Int(R.next() * Double(groups.count)), b = tIdx % 3 == 0 ? 0 : Int(R.next() * Double(groups.count))
            if a == b { continue }
            let i = groups[a][Int(R.next() * Double(groups[a].count))], j = groups[b][Int(R.next() * Double(groups[b].count))]
            addEdge(i, j, hypot(rx[i] - rx[j], ry[i] - ry[j]), 1, (R.next() - 0.5) * 0.5)
        }
        let h = groups[0][0]
        hub = h
        rx[h] = 6; ry[h] = -4; x[h] = 6; y[h] = -4; radius[h] = 4.6; name[h] = "MOC-数字花园索引"
        for _ in 0..<34 {
            let g = groups[Int(R.next() * Double(groups.count))], j = g[Int(R.next() * Double(g.count))]
            if j != h { addEdge(h, j, hypot(rx[h] - rx[j], ry[h] - ry[j]), 2, 0) }
        }
        adjacency = Array(repeating: [], count: rx.count)
        for e in ea.indices { degree[ea[e]] += 1; degree[eb[e]] += 1; adjacency[ea[e]].append(e); adjacency[eb[e]].append(e) }
        mass = degree.map { max(1, Double($0) / 4) }
        fx = Array(repeating: 0, count: rx.count); fy = fx
        for _ in 0..<900 {
            let a = R.next() * 6.283, rr = Self.radius * (0.55 + 0.45 * sqrt(R.next())) + R.gauss() * 5
            let size = 0.4 + R.next() * 0.55                 // same call order as the Page: size, color, alpha, phase
            let ti = R.next() < 0.72 ? -1 : Int(R.next() * 9)
            dA.append(a); dR.append(rr); dSize.append(size)
            dAlpha.append((0.22 + R.next() * 0.38) * max(0, 1 - max(0, rr - Self.radius * 0.8) / (Self.radius * 0.3)))
            dPh.append(R.next() * 6.28); dTopic.append(ti)
        }
        groupsCache = groups
    }
    private(set) var groupsCache: [[Int]] = []

    private func addEdge(_ a: Int, _ b: Int, _ r: Double, _ k: Int, _ bd: Double) {
        ea.append(a); eb.append(b); rest.append(r); kind.append(k); bend.append(bd)
    }

    // MARK: physics (same constants as the Page)

    func advance(to now: Date) {
        let dt = min(0.05, now.timeIntervalSince(lastTime ?? now))
        lastTime = now
        runDemo(dt)
        for _ in 0..<3 { step(dt / 3) }
    }

    private func step(_ dt: Double) {
        guard dt > 0 else { return }
        t += dt
        let idleSpin = reduceMotion ? 0 : 0.018
        rot += spin * dt; spin += (idleSpin - spin) * min(1, dt * 0.8)
        let flow = reduceMotion ? 0.0 : 1.0, c = cos(rot), s = sin(rot)
        for i in rx.indices {
            var tx = rx[i] * c - ry[i] * s, ty = rx[i] * s + ry[i] * c
            tx += sin(t * 0.55 + phase[i]) * 1.1 * flow; ty += cos(t * 0.47 + phase[i] * 1.3) * 1.1 * flow
            fx[i] = (tx - x[i]) * 0.05; fy[i] = (ty - y[i]) * 0.05
        }
        for e in ea.indices {
            let a = ea[e], b = eb[e], dx = x[b] - x[a], dy = y[b] - y[a], d = max(0.01, hypot(dx, dy))
            let k = kind[e] == 0 ? 0.45 : kind[e] == 2 ? 0.1 : 0.16
            let f = (d - rest[e]) * k / d
            fx[a] += dx * f; fy[a] += dy * f; fx[b] -= dx * f; fy[b] -= dy * f
        }
        let damp = pow(0.02, dt)
        var pinned = -1, px = 0.0, py = 0.0
        if case let .node(i, dxp, dyp) = drag { pinned = i; px = dxp; py = dyp }
        for i in rx.indices {
            if i == pinned { x[i] = px; y[i] = py; vx[i] = 0; vy[i] = 0; continue }
            vx[i] = (vx[i] + fx[i] * dt / mass[i]) * damp; vy[i] = (vy[i] + fy[i] * dt / mass[i]) * damp
            x[i] += vx[i] * dt * 60; y[i] += vy[i] * dt * 60
        }
    }

    /// A short self-demo on first appearance, so the motion is visible before the first touch.
    private func runDemo(_ dt: Double) {
        guard var clock = demoClock, !reduceMotion else { demoClock = nil; return }
        clock += dt; demoClock = clock
        let target = groupsCache[2][5]
        if clock < 0.2 { return }
        if clock < 1.6 {
            if demoStart == nil { demoStart = (x[target], y[target]) }
            let k = sin((clock - 0.2) * 2.2)
            drag = .node(i: target, x: demoStart!.0 + k * 48, y: demoStart!.1 - k * 30)
        } else {
            if case .node(let i, _, _) = drag, i == target { drag = nil }
            demoClock = nil
        }
    }

    // MARK: interaction (positions are relative to the graph origin)

    /// `px`/`py` are world coordinates; the hit radius stays ~18 pt on screen
    /// at any zoom, so zoomed-in nodes are not harder to tap.
    func hitTest(_ px: Double, _ py: Double) -> Int? {
        // Keep taps easy when zoomed in, but do not let the hit radius swallow
        // the whole graph when zoomed far out (that would make it impossible to
        // start a pan anywhere).
        let threshold = min(18.0 / zoom, 18.0)
        var best: Int?, bd = threshold * threshold
        let bonus = min(60.0 / (zoom * zoom), 60.0)
        for i in rx.indices {
            let d = (x[i] - px) * (x[i] - px) + (y[i] - py) * (y[i] - py) - (core[i] || i == hub ? bonus : 0)
            if d < bd { bd = d; best = i }
        }
        return best
    }

    func begin(at p: CGPoint, origin: CGPoint, now: Date) {
        demoClock = nil
        // `origin` is the graph centre plus pan; divide by zoom to get world coordinates.
        let gx = (Double(p.x - origin.x)) / zoom, gy = (Double(p.y - origin.y)) / zoom
        if let i = hitTest(gx, gy) {
            drag = .node(i: i, x: gx, y: gy); select(i)
        } else {
            drag = .pan(px: Double(p.x), py: Double(p.y))
            tapStart = p; tapMoved = false
        }
    }

    func move(to p: CGPoint, origin: CGPoint, now: Date) {
        switch drag {
        case .node(let i, _, _):
            drag = .node(i: i, x: Double(p.x - origin.x) / zoom, y: Double(p.y - origin.y) / zoom)
        case .pan(let px, let py):
            if let s = tapStart, hypot(Double(p.x - s.x), Double(p.y - s.y)) > 6 {
                tapMoved = true
            }
            panX += Double(p.x) - px; panY += Double(p.y) - py
            drag = .pan(px: Double(p.x), py: Double(p.y))
        case nil: break
        }
    }

    /// Pinch zoom anchored at the gesture centroid: the world point under the
    /// fingers stays put while the scale changes.
    func setZoom(_ raw: Double, anchor p: CGPoint, origin: CGPoint) {
        // Obsidian-like range: the whole graph shrinks to a thumbnail or a
        // single note fills the screen.
        let z = min(max(raw, 0.05), 8.0)
        guard z != zoom else { return }
        let wx = (Double(p.x - origin.x) - panX) / zoom
        let wy = (Double(p.y - origin.y) - panY) / zoom
        zoom = z
        panX = Double(p.x - origin.x) - wx * z
        panY = Double(p.y - origin.y) - wy * z
    }

    /// Tapping empty space (no drag) clears the selection, like the source graph.
    func end() {
        if case .pan = drag, !tapMoved { selected = nil }
        drag = nil
        tapStart = nil
    }

    /// Two-finger gestures cancel the one-finger drag without treating the
    /// touch as a tap (which would clear the selection).
    func cancelDrag() {
        drag = nil
        tapStart = nil
    }

    func select(_ i: Int) { if selected != i { selected = i } }

    func displayName(_ i: Int) -> String { name[i].isEmpty ? "\(wikiGraphTopics[topic[i]].name) · 笔记 \(i)" : name[i] }
    var selectedLinks: Int { selected.map { adjacency[$0].count } ?? 0 }
    var noteCount: Int { rx.count }
    var edgeCount: Int { ea.count }
}

// MARK: - Drawing

private extension WikiGraphSim {
    func draw(_ ctx: inout GraphicsContext, size: CGSize, scheme: ColorScheme) {
        let X = Double(size.width) / 2 + panX, Y = Double(size.height) / 2 + 4 + panY
        let c = cos(rot), s = sin(rot), z = zoom

        // soft tint under each topic
        for sp in spots {
            let px = X + (sp.dx * c - sp.dy * s) * z, py = Y + (sp.dx * s + sp.dy * c) * z
            let tp = wikiGraphTopics[sp.topic]
            let rr = 62 * z
            ctx.fill(Path(ellipseIn: CGRect(x: px - rr, y: py - rr, width: rr * 2, height: rr * 2)),
                     with: .radialGradient(Gradient(colors: [tp.color(0.09), tp.color(0)]), center: CGPoint(x: px, y: py), startRadius: 0, endRadius: rr))
        }

        // mesh inside each topic: one path per color
        var mesh = Array(repeating: Path(), count: wikiGraphTopics.count)
        for e in ea.indices where kind[e] == 0 {
            let a = ea[e], b = eb[e]
            mesh[topic[a]].move(to: CGPoint(x: X + x[a] * z, y: Y + y[a] * z)); mesh[topic[a]].addLine(to: CGPoint(x: X + x[b] * z, y: Y + y[b] * z))
        }
        for (ti, p) in mesh.enumerated() { ctx.stroke(p, with: .color(wikiGraphTopics[ti].color(0.4)), lineWidth: 0.42 * z) }

        // bridges between topics: gentle curves, gradient from one topic color to the other
        for e in ea.indices where kind[e] == 1 {
            let a = ea[e], b = eb[e]
            let pa = CGPoint(x: X + x[a] * z, y: Y + y[a] * z), pb = CGPoint(x: X + x[b] * z, y: Y + y[b] * z)
            let mx = (x[a] + x[b]) / 2, my = (y[a] + y[b]) / 2, bd = bend[e]
            var p = Path(); p.move(to: pa)
            p.addQuadCurve(to: pb, control: CGPoint(x: X + (mx - (y[b] - y[a]) * bd) * z, y: Y + (my + (x[b] - x[a]) * bd) * z))
            ctx.stroke(p, with: .linearGradient(Gradient(colors: [wikiGraphTopics[topic[a]].color(0.16), wikiGraphTopics[topic[b]].color(0.16)]),
                                                startPoint: pa, endPoint: pb), lineWidth: 0.3 * z)
        }

        // the selected note's links, drawn darker
        if let sel = selected {
            let ps = CGPoint(x: X + x[sel] * z, y: Y + y[sel] * z)
            let selColor = sel == hub ? hubColor : wikiGraphTopics[topic[sel]].color
            for e in adjacency[sel] {
                let o = ea[e] == sel ? eb[e] : ea[e], po = CGPoint(x: X + x[o] * z, y: Y + y[o] * z)
                var p = Path(); p.move(to: ps); p.addLine(to: po)
                ctx.stroke(p, with: .linearGradient(Gradient(colors: [selColor.opacity(0.6), selColor.opacity(0.1)]), startPoint: ps, endPoint: po), lineWidth: 0.6 * z)
            }
        }

        // dust ring: unlinked notes, bucketed by color and alpha so it stays a handful of fills
        var buckets: [Int: Path] = [:]
        for i in dA.indices {
            let a = dA[i] + rot * 0.85 + (reduceMotion ? 0 : sin(t * 0.3 + dPh[i]) * 0.004)
            let tw = reduceMotion ? 1 : 0.75 + 0.25 * sin(t * 1.2 + dPh[i] * 3)
            let alpha = dAlpha[i] * tw
            let key = (dTopic[i] + 1) * 16 + min(15, Int(alpha * 25))
            let r = dSize[i] * z, cx = X + cos(a) * dR[i] * z, cy = Y + sin(a) * dR[i] * z
            buckets[key, default: Path()].addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }
        for (key, p) in buckets {
            let ti = key / 16 - 1, alpha = (Double(key % 16) + 0.5) / 25
            let col = ti < 0 ? Color(.sRGB, red: dustGray.0 / 255, green: dustGray.1 / 255, blue: dustGray.2 / 255) : wikiGraphTopics[ti].color
            ctx.fill(p, with: .color(col.opacity(alpha)))
        }

        // notes: plain dots, one path per color (core notes fully opaque)
        let selIndex = selected ?? -1
        var dots = Array(repeating: Path(), count: wikiGraphTopics.count * 2)
        for i in rx.indices where i != hub {
            let r = radius[i] * (i == selIndex ? 1.6 : 1) * z
            dots[topic[i] * 2 + (core[i] ? 1 : 0)].addEllipse(in: CGRect(x: X + x[i] * z - r, y: Y + y[i] * z - r, width: r * 2, height: r * 2))
        }
        for (k, p) in dots.enumerated() { ctx.fill(p, with: .color(wikiGraphTopics[k / 2].color(k % 2 == 1 ? 1 : 0.88))) }
        let hr = radius[hub] * z
        ctx.fill(Path(ellipseIn: CGRect(x: X + x[hub] * z - hr, y: Y + y[hub] * z - hr, width: hr * 2, height: hr * 2)), with: .color(hubColor))

        // Only a selected note gets a label: no selection, no text. The size is
        // fixed to the view (not the zoom) and small, like the source graph —
        // zooming shows more of the graph instead of giant labels.
        if let sel = selected, z >= 0.35 {
            let ps = CGPoint(x: X + x[sel] * z, y: Y + y[sel] * z)
            let shortSide = Double(min(size.width, size.height))
            let fontSize = min(max(shortSide / 390 * 10, 9), 11)
            let label = ctx.resolve(
                Text(displayName(sel))
                    .font(WikiStyle.font(CGFloat(fontSize), weight: .medium))
                    .foregroundColor(WikiStyle.ink(scheme))
            )
            ctx.draw(label, at: CGPoint(x: ps.x + 8, y: ps.y + 10), anchor: .topLeading)
        }
    }
}

// MARK: - Frame probe

/// 低频帧率探针：5 秒窗口里只要出现 ≥50 ms 的帧间隔就写一条
/// `wiki.graph.frame`，没有掉帧就什么都不写。用来真机对照
/// 「后台流式中 vs 空闲」两组，判断图谱是否被主线程工作拖慢。
private final class WikiGraphFrameProbe {
    private var last: Date?
    private var windowStart: Date?
    private var frames = 0
    private var slow = 0
    private var worst = 0.0

    func record(_ now: Date, nodes: Int, zoom: Double) {
        guard let last else {
            self.last = now
            windowStart = now
            return
        }
        let ms = now.timeIntervalSince(last) * 1000
        self.last = now
        // 暂停后第一帧、或系统卡到秒级：当作恢复噪声，重新开窗。
        guard ms < 1000 else {
            windowStart = now; frames = 0; slow = 0; worst = 0
            return
        }
        let start = windowStart ?? now
        windowStart = start
        frames += 1
        if ms >= 50 { slow += 1 }
        worst = max(worst, ms)
        let span = now.timeIntervalSince(start)
        guard span >= 5 else { return }
        if worst >= 50 {
            ClientDiagnosticsLog.shared.record(
                kind: "wiki.graph.frame",
                detail: [
                    "windowS": String(format: "%.1f", span),
                    "frames": String(frames),
                    "slow": String(slow),
                    "worstMs": String(format: "%.0f", worst),
                    "nodes": String(nodes),
                    "zoom": String(format: "%.2f", zoom),
                ],
                dedupe: false
            )
        }
        frames = 0; slow = 0; worst = 0; windowStart = now
    }
}

// MARK: - Graph canvas

struct WikiGraphCanvas: View {
    @ObservedObject var sim: WikiGraphSim
    let isActive: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var touching = false
    @State private var pinching = false
    @State private var rotating = false
    @State private var zoomBase: Double?
    @State private var rotationBase: Double?
    @State private var frameProbe = WikiGraphFrameProbe()

    var body: some View {
        GeometryReader { geo in
            let origin = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2 + 4)
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isActive)) { tl in
                Canvas { ctx, size in
                    if isActive {
                        frameProbe.record(tl.date, nodes: sim.noteCount, zoom: sim.zoom)
                    }
                    sim.advance(to: tl.date)
                    sim.draw(&ctx, size: size, scheme: scheme)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard !pinching, !rotating else { return }
                        let o = CGPoint(x: Double(origin.x) + sim.panX, y: Double(origin.y) + sim.panY)
                        if !touching { touching = true; sim.begin(at: v.startLocation, origin: o, now: .now) }
                        sim.move(to: v.location, origin: o, now: .now)
                    }
                    .onEnded { _ in touching = false; sim.end() }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { v in
                        if !pinching {
                            pinching = true
                            sim.cancelDrag()
                        }
                        if zoomBase == nil { zoomBase = sim.zoom }
                        let anchor = CGPoint(
                            x: v.startAnchor.x * geo.size.width,
                            y: v.startAnchor.y * geo.size.height
                        )
                        sim.setZoom((zoomBase ?? sim.zoom) * v.magnification, anchor: anchor, origin: origin)
                    }
                    .onEnded { _ in
                        pinching = false
                        zoomBase = nil
                        touching = false
                        sim.end()
                    }
            )
            .simultaneousGesture(
                RotateGesture()
                    .onChanged { v in
                        if !rotating {
                            rotating = true
                            sim.cancelDrag()
                            sim.spin = 0
                            rotationBase = sim.rot
                        }
                        sim.rot = (rotationBase ?? sim.rot) + v.rotation.radians
                    }
                    .onEnded { _ in
                        rotating = false
                        rotationBase = nil
                    }
            )
        }
        .onAppear { sim.reduceMotion = reduceMotion }
        .onChange(of: reduceMotion) { _, v in sim.reduceMotion = v }
        .accessibilityElement()
        .accessibilityLabel("关系图谱，\(sim.noteCount) 篇笔记")
        .accessibilityValue(
            sim.selected.map { "已选中 \(sim.displayName($0))，链接 \(sim.selectedLinks) 篇" }
                ?? "未选中笔记"
        )
        .accessibilityAddTraits(.allowsDirectInteraction)
    }
}

// MARK: - Info panel

/// 图例与统计：不常驻，收在导航栏的「图例」按钮后面（系统 sheet）。
/// 字体与发丝线统一走 WikiStyle。
struct WikiGraphInfoPanel: View {
    @ObservedObject var sim: WikiGraphSim

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("图例与统计")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.header(scheme))
            stats
            legend
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WikiStyle.background(scheme))
    }

    private var stats: some View {
        (Text("\(sim.noteCount)")
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundColor(WikiStyle.ink(scheme))
         + Text(" 篇笔记 · ")
            .font(WikiStyle.font(13))
            .foregroundColor(WikiStyle.secondary(scheme))
         + Text("\(sim.edgeCount)")
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundColor(WikiStyle.ink(scheme))
         + Text(" 条链接")
            .font(WikiStyle.font(13))
            .foregroundColor(WikiStyle.secondary(scheme)))
    }

    private var legend: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3),
            alignment: .leading,
            spacing: 9
        ) {
            ForEach(wikiGraphTopics.indices, id: \.self) { i in
                let tp = wikiGraphTopics[i]
                HStack(spacing: 6) {
                    Circle().fill(tp.color).frame(width: 8, height: 8)
                    Text(tp.name)
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(1)
                    Text("\(tp.count)")
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                }
            }
        }
    }

}

/// 选中节点的信息：一张浮在页面上的纸片，不像设置行那样贴满整宽。
/// 整张纸片可点，右侧是陶土色文字按钮，和 Wiki 的纸物件语言一致。
struct WikiGraphSelectionBar: View {
    @ObservedObject var sim: WikiGraphSim
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var selectedTopic: WikiGraphTopic? {
        sim.selected.map { wikiGraphTopics[sim.topic[$0]] }
    }

    var body: some View {
        if let selection = sim.selected, let topic = selectedTopic {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(selection == sim.hub ? hubColor : topic.color)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sim.displayName(selection))
                            .font(WikiStyle.font(15, weight: .medium))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                        Text("\(sim.selectedLinks) 条链接 · \(topic.name)")
                            .font(WikiStyle.font(12))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 10)
                    HStack(spacing: 3) {
                        Text("打开")
                            .font(WikiStyle.font(13, weight: .medium))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(WikiStyle.accent)
                }
                .padding(.horizontal, 16)
                .frame(height: 58)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(WikiStyle.card(scheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1 / UIScreen.main.scale)
                )
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.30 : 0.05),
                    radius: 12,
                    x: 0,
                    y: 4
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityLabel("打开笔记 \(sim.displayName(selection))")
        }
    }
}

// MARK: - Page

struct WikiGraphScreen: View {
    @StateObject private var sim = WikiGraphSim()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var showsDemoNotice = false
    @State private var showsLegend = false

    /// 常驻壳不会自动停离屏页面：页面在栈顶、tab 可见、app 在前台、图例 sheet
    /// 没盖住图谱，四者同时成立才驱动。
    private var isActive: Bool {
        appeared && shellTabVisible && scenePhase == .active && !showsLegend
    }

    var body: some View {
        VStack(spacing: 0) {
            WikiGraphCanvas(sim: sim, isActive: isActive)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            WikiGraphSelectionBar(sim: sim) { showsDemoNotice = true }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle("关系图谱")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showsLegend = true } label: {
                    AppSymbol("anthropicon.info", size: 17)
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel("图例")
            }
        }
        .sheet(isPresented: $showsLegend) {
            WikiGraphInfoPanel(sim: sim)
                .presentationDetents([.height(300), .medium])
                .presentationDragIndicator(.visible)
        }
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .onChange(of: reduceMotion) { _, v in sim.reduceMotion = v }
        .alert("演示版", isPresented: $showsDemoNotice) {
            Button("好", role: .cancel) {}
        } message: {
            Text("接入真实数据后，这里会打开选中的笔记。")
        }
    }
}

#Preview("Wiki · 关系图谱") { WikiGraphScreen() }
