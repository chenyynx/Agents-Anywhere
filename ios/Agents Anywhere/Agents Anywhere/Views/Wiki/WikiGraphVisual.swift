import Combine
import SwiftUI
import UIKit

// Wiki relationship graph — visual layer, ported from the final
// "Wiki 关系图谱 动态预览" Page (graph-cosmos.html) and adapted to AA:
// optional selection, infinite canvas (0.12–8× zoom around the graph
// centre, unbounded pan at any zoom), no two-finger rotation, and
// visibility-gated driving. Page chrome lives in WikiGraphScreen.swift.
//
// What it does:
// - Physics: spring links, mass = links/4, slow ~2 s settle; drag a note and its neighbours follow.
// - Life: twinkle, irregular scintillation, flares, neuron-like firing (no travelling dots), an uneven heartbeat,
//   topics breathing, coherent currents and depth.
// - Welcome on first appearance: the hub wakes, lights come on along the links, then links and gas fade in
//   and the graph swirls into place. A touch skips it.
// - Interaction: pinch zoom 0.12–8× around the pinch midpoint, unbounded pan at any zoom,
//   double-tap empty space to reset, tap a note to focus (tiers 1 / 1 / 0.6 / 0.2),
//   tap empty space to release the selection.
// - Dark mode, "星云效果" switch: on = nebulae, dust lanes, motes and starlight; off = clear sky (galactic band,
//   glowing filaments, meteors). Stars resolve into crisp discs when zoomed in.
// - Light mode, "细胞质感" switch: on = brightfield cells with dye stain and fluorescence; off = clear flat dots,
//   ink-like activity, no heartbeat.
// - Reduce Motion: no welcome, spin, drift, twinkle or firing.
// Requires iOS 17. No dependencies. Graph UI only; no other Wiki code is touched.
// Note: the original brief banned colored or glowing visuals; the user chose this direction explicitly.

// MARK: - Colour

struct RGB: Hashable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    func color(_ a: Double = 1) -> Color { Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: max(0, min(1, a))) }
    var cg: (CGFloat, CGFloat, CGFloat) { (r / 255, g / 255, b / 255) }
    func lifted(_ k: Double = 0.32) -> RGB { RGB((r + (255 - r) * k).rounded(), (g + (255 - g) * k).rounded(), (b + (255 - b) * k).rounded()) }
    func scaled(_ k: Double) -> RGB { RGB((r * k).rounded(), (g * k).rounded(), (b * k).rounded()) }
    /// Same as the Page's "r,g,b" string; some seeds depend on its length.
    var key: String { "\(Int(r)),\(Int(g)),\(Int(b))" }
}

struct WikiGraphTopic {
    let name: String, rgb: RGB, count: Int
    var dark: RGB { rgb.lifted() }
}

let wikiGraphTopics: [WikiGraphTopic] = [
    .init(name: "MOC 索引", rgb: RGB(196, 64, 86), count: 312),
    .init(name: "零散信息", rgb: RGB(226, 118, 92), count: 268),
    .init(name: "Agent 记忆", rgb: RGB(230, 158, 94), count: 241),
    .init(name: "Projects", rgb: RGB(204, 176, 86), count: 186),
    .init(name: "Raw 资料", rgb: RGB(124, 176, 118), count: 402),
    .init(name: "关于我", rgb: RGB(76, 164, 150), count: 97),
    .init(name: "阅读", rgb: RGB(92, 140, 200), count: 355),
    .init(name: "旅行", rgb: RGB(132, 118, 196), count: 148),
    .init(name: "其他", rgb: RGB(198, 118, 168), count: 297),
]
private let coreNames: [[String]] = [
    ["MOC-数字花园索引", "环境档案", "补充材料", "长期记忆规则"], ["零散信息", "4409", "临时想法"], ["Agent-长期记忆", "用户偏好", "对话摘要"],
    ["AA 重设计", "Wiki 质感", "Creed 架构"], ["Raw-原始资料", "采访录音", "网页剪藏"], ["关于 Jin bung", "习惯", "目标"],
    ["卡夫卡", "读书笔记", "书单"], ["香港", "东京行程", "签证"], ["草稿", "杂项", "收集箱"],
]
private let hubLight = RGB(150, 32, 52), hubDarkStar = RGB(255, 150, 170)
private let hubCell = RGB(176, 48, 66), hubNucleus = RGB(110, 18, 34)
private let dustGray = RGB(160, 156, 150), dustDark = RGB(226, 230, 245)
private let temps: [RGB] = [RGB(155, 176, 255), RGB(170, 191, 255), RGB(202, 215, 255), RGB(248, 247, 255), RGB(255, 244, 234), RGB(255, 226, 190), RGB(255, 204, 111)]

/// The same Park–Miller generator as the Page, so layouts match exactly.
private struct PM {
    var s: Double
    init(_ seed: Double) { s = seed }
    mutating func next() -> Double { s = (s * 16807).truncatingRemainder(dividingBy: 2147483647); return s / 2147483647 }
    mutating func gauss() -> Double { var u = 0.0; for _ in 0..<4 { u += next() }; return (u - 2) / 2 }
}
private func smooth(_ x: Double) -> Double { x <= 0 ? 0 : x >= 1 ? 1 : x * x * (3 - 2 * x) }
private func rnd() -> Double { Double.random(in: 0..<1) }

// MARK: - Baked textures (sprites, nebulae, cells)

private enum Bake {
    static func context(_ w: Int, _ h: Int) -> CGContext {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)   // y-down, like the Page's canvas
        return c
    }
    static func gradient(_ stops: [(Double, RGB, Double)]) -> CGGradient {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let comps = stops.flatMap { s -> [CGFloat] in let (r, g, b) = s.1.cg; return [r, g, b, CGFloat(s.2)] }
        return CGGradient(colorSpace: cs, colorComponents: comps, locations: stops.map { CGFloat($0.0) }, count: stops.count)!
    }
    static func radial(_ c: CGContext, _ stops: [(Double, RGB, Double)], c0: CGPoint, r0: CGFloat, c1: CGPoint, r1: CGFloat) {
        c.drawRadialGradient(gradient(stops), startCenter: c0, startRadius: r0, endCenter: c1, endRadius: r1, options: [])
    }
    static let white = RGB(255, 255, 255)

    /// Star core (hard) or bloom (soft).
    static func sprite(_ rgb: RGB, soft: Bool) -> CGImage {
        let c = context(96, 96), p = CGPoint(x: 48, y: 48)
        let stops: [(Double, RGB, Double)] = soft
            ? [(0, rgb, 1), (0.25, rgb, 0.45), (0.6, rgb, 0.1), (1, rgb, 0)]
            : [(0, white, 1), (0.05, rgb, 1), (0.12, rgb, 0.55), (0.28, rgb, 0.16), (0.55, rgb, 0.04), (1, rgb, 0)]
        radial(c, stops, c0: p, r0: 0, c1: p, r1: 48)
        return c.makeImage()!
    }

    /// Value-noise fbm, the same construction as the Page.
    final class Noise {
        var P = [Float](repeating: 0, count: 65536)
        init(_ seed: Double) { var r = PM(seed * 9301 + 49297); for i in 0..<P.count { P[i] = Float(r.next()) } }
        @inline(__always) func at(_ x: Int, _ y: Int) -> Double { Double(P[((y & 255) << 8) | (x & 255)]) }
        func callAsFunction(_ x: Double, _ y: Double) -> Double {
            let xi = Int(floor(x)), yi = Int(floor(y))
            var xf = x - floor(x), yf = y - floor(y); xf = xf * xf * (3 - 2 * xf); yf = yf * yf * (3 - 2 * yf)
            let a = at(xi, yi), b = at(xi + 1, yi), c = at(xi, yi + 1), d = at(xi + 1, yi + 1)
            return a + (b - a) * xf + (c - a) * yf + (a - b - c + d) * xf * yf
        }
    }

    static func image(_ size: Int, _ pixel: (Int, Int) -> (Double, Double, Double, Double)) -> CGImage {
        var data = [UInt8](repeating: 0, count: size * size * 4)
        for j in 0..<size { for i in 0..<size {
            let (r, g, b, a) = pixel(i, j), k = (j * size + i) * 4, al = max(0, min(255, a))
            data[k] = UInt8(max(0, min(255, r * al / 255))); data[k + 1] = UInt8(max(0, min(255, g * al / 255)))
            data[k + 2] = UInt8(max(0, min(255, b * al / 255))); data[k + 3] = UInt8(al)
        } }
        let provider = CGDataProvider(data: Data(data) as CFData)!
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    static func nebula(_ rgb: RGB, seed: Double, size: Int = 180) -> CGImage {
        let nz = Noise(seed), nz2 = Noise(seed + 7), s = Double(size)
        return image(size) { i, j in
            let u = Double(i) / s * 2 - 1, v = Double(j) / s * 2 - 1, rr = hypot(u, v)
            var f = 0.0, amp = 0.55, fr = 3.2
            for _ in 0..<5 { f += nz(u * fr + 11, v * fr + 5) * amp; amp *= 0.5; fr *= 2.03 }
            var w = 0.0; amp = 0.5; fr = 4
            for _ in 0..<4 { w += (1 - abs(nz2(u * fr + 3, v * fr + 9) * 2 - 1)) * amp; amp *= 0.5; fr *= 2.1 }
            let fall = max(0, 1 - rr * rr)
            let a = pow(max(0, f - 0.32) * 1.7, 1.6) * fall + pow(w * 0.62, 3) * fall * 0.7, hot = min(1, a * 1.4)
            return (rgb.r + (255 - rgb.r) * hot * 0.35, rgb.g + (255 - rgb.g) * hot * 0.3, rgb.b + (255 - rgb.b) * hot * 0.25, min(255, a * 255 * 0.85))
        }
    }

    static func dustLane(seed: Double, size: Int = 180) -> CGImage {
        let nz = Noise(seed), s = Double(size)
        return image(size) { i, j in
            let u = Double(i) / s * 2 - 1, v = Double(j) / s * 2 - 1, rr = hypot(u, v)
            var f = 0.0, amp = 0.6, fr = 2.6
            for _ in 0..<5 { f += nz(u * fr + 2, v * fr + 7) * amp; amp *= 0.5; fr *= 2 }
            return (4, 3, 8, min(255, max(0, f - 0.52) * 2.6 * max(0, 1 - rr) * 255))
        }
    }

    /// A brightfield cell: translucent body, refractive membrane, granules, a light crescent and a bright edge.
    static func cell(_ rgb: RGB) -> CGImage {
        let c = context(72, 72), R0: CGFloat = 34, ctr = CGPoint(x: 36, y: 36)
        c.saveGState()
        c.addEllipse(in: CGRect(x: 2, y: 2, width: 68, height: 68)); c.clip()
        radial(c, [(0, rgb, 0.13), (0.62, rgb, 0.2), (0.84, rgb, 0.42), (0.93, rgb, 0.7), (1, rgb, 0)], c0: ctr, r0: 0, c1: ctr, r1: R0)
        c.restoreGState()
        var q = PM(Double(rgb.key.count * 131))
        for _ in 0..<26 {
            let a = q.next() * 6.28, d = sqrt(q.next()) * 34 * 0.78, al = 0.12 + q.next() * 0.18, r = 0.6 + q.next() * 1.1
            let (cr, cg, cb) = rgb.cg
            c.setFillColor(red: cr, green: cg, blue: cb, alpha: CGFloat(al))
            c.fillEllipse(in: CGRect(x: 36 + cos(a) * d - r, y: 36 + sin(a) * d - r, width: r * 2, height: r * 2))
        }
        c.saveGState()
        c.addEllipse(in: CGRect(x: 36 - R0 * 0.95, y: 36 - R0 * 0.95, width: R0 * 1.9, height: R0 * 1.9)); c.clip()
        let hl = CGPoint(x: 36 - R0 * 0.32, y: 36 - R0 * 0.38)
        radial(c, [(0, white, 0.65), (1, white, 0)], c0: hl, r0: 0, c1: hl, r1: R0 * 0.75)
        c.restoreGState()
        c.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.55); c.setLineWidth(1.2)
        let rr = R0 * 0.86
        for k in 0...24 {   // the bright edge arc on the upper left (from 189° to 297°)
            let a = Double.pi * (1.05 + 0.6 * Double(k) / 24), p = CGPoint(x: 36 + cos(a) * rr, y: 36 + sin(a) * rr)
            k == 0 ? c.move(to: p) : c.addLine(to: p)
        }
        c.strokePath()
        return c.makeImage()!
    }
}

// MARK: - Simulation

/// UserDefaults keys for the graph switches. Only a manual change writes; the
/// intro nebula auto-fade stays in-memory so the nebula still greets the next
/// visit. Defaults are unchanged when nothing is stored.
enum WikiGraphSettings {
    static let labels = "aa.wiki.graph.labels"
    static let allLabels = "aa.wiki.graph.allLabels"
    static let nebula = "aa.wiki.graph.nebula"
    static let stars = "aa.wiki.graph.stars"
    static let cells = "aa.wiki.graph.cells"

    static func stored(_ key: String, default fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    static func store(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

final class WikiGraphSim: ObservableObject {
    /// The topics shown in the legend; the palette global keeps the ambient texture colours.
    var topics: [WikiGraphTopic] = []
    /// 1 for islands a real topic uses, 0 for the prototype's spare islands.
    var spotAlpha: [Double] = Array(repeating: 1, count: WikiGraphSim.spotTable.count)
    /// The walk hit its file ceiling; some notes are missing from the graph.
    var truncated = false
    // nodes
    var rx: [Double] = [], ry: [Double] = [], x: [Double] = [], y: [Double] = []
    var vx: [Double] = [], vy: [Double] = [], fx: [Double] = [], fy: [Double] = []
    var radius: [Double] = [], phase: [Double] = [], mass: [Double] = [], depthZ: [Double] = []
    var topic: [Int] = [], spot: [Int] = [], core: [Bool] = [], name: [String] = [], degree: [Int] = []
    /// Vault-relative path per node, for opening the note.
    var paths: [String] = []
    var glow: [Double] = [], tf: [Double] = [], tp: [Double] = [], bright: [Double] = [], brightTarget: [Double] = []
    var nucX: [Double] = [], nucY: [Double] = []
    // edges: kind 0 = inside a topic, 1 = bridge between topics, 2 = hub link
    var ea: [Int] = [], eb: [Int] = [], rest: [Double] = [], kind: [Int] = [], bend: [Double] = []
    var adjacency: [[Int]] = []
    var spots: [(dx: Double, dy: Double, r: Double, topic: Int)] = [], topicPhase: [Double] = []
    var groups: [[Int]] = []
    var zOrder: [Int] = []
    // light-mode dust ring
    var dA: [Double] = [], dR: [Double] = [], dSize: [Double] = [], dAlpha: [Double] = [], dPh: [Double] = [], dTopic: [Int] = []

    private(set) var hub = 0
    /// Nothing is selected on entry: the label only appears after a tap.
    @Published private(set) var selected: Int?
    /// 星云偏好只在手动切换时落盘（setNebula）。入场行为由上次选择决定：
    /// 上次关掉 → 进场先亮几秒再淡出；上次开着或从未设置 → 保持不消失。
    @Published var nebulaOn = true
    @Published var cellsOn = true {
        didSet { WikiGraphSettings.store(WikiGraphSettings.cells, cellsOn) }
    }
    /// Dark-mode star field: background stars, the galactic band and meteors.
    @Published var starsOn = true {
        didSet { WikiGraphSettings.store(WikiGraphSettings.stars, starsOn) }
    }
    var starA = 1.0
    /// 渐进式节点标签开关。
    @Published var labelsOn = true {
        didSet { WikiGraphSettings.store(WikiGraphSettings.labels, labelsOn) }
    }
    /// 「全部标签」：不论缩放都画每个节点的标签，取消上限、优先级和重叠
    /// 过滤（仍跳过未出现和屏幕外的节点）。默认关。
    @Published var allLabels = false {
        didSet { WikiGraphSettings.store(WikiGraphSettings.allLabels, allLabels) }
    }
    /// 入场星云还在等自动淡出。只有「上次设置为关」时为 true：进场先亮几秒再
    /// 淡出，然后一直保持关；手动改开关会立刻取消这个待淡出。
    var autoFadeNebula = false

    func setNebula(_ on: Bool) {
        autoFadeNebula = false
        nebulaOn = on
        WikiGraphSettings.store(WikiGraphSettings.nebula, on)
    }

    /// Label priority: hub, core, then degree. Built once in init.
    var labelOrder: [Int] = []

    // view state
    var rot = -0.55, spin = 0.38, panX = 0.0, panY = 0.0, t = 0.0, Z = 1.0
    /// Node labels stay hidden through the opening, then fade in.
    var labelAlpha = 0.0
    var zoomTarget: Double?
    var size = CGSize(width: 365, height: 392)
    var dark = false
    var reduceMotion = false { didSet { if reduceMotion { skipWelcome(); spin = 0; rot = 0 } } }
    private var lastTime: Date?

    // focus
    var focus = 0.0, focusTarget = 0.0
    var level: [UInt8] = []
    private let tierWeight: [Double] = [1, 1, 0.6, 0.2]
    // switches crossfade
    var nebA = 1.0, cellA = 1.0
    // welcome
    var ti = 0.0, IE = 0.0, IB = 0.0
    var app: [Double] = [], arrival: [Double] = [], arrived: [Bool] = []
    var tagOpacity = 0.0
    // life
    struct Pulse { var e: Int, from: Int, to: Int, p = 0.0, dur: Double, depth: Int, wait: Double, amp: Double, hit = false }
    var pulses: [Pulse] = [], queued: [Pulse] = []
    var ripples: [(x: Double, y: Double, age: Double)] = []
    var beat = 0.0, nextBeat = 2.4
    // cosmos
    struct BgStar { var a, rr, m: Double; var temp: Int; var layer, ph, sf: Double }
    struct Mote { var k: Int; var ox, oy, ph, sp: Double }
    struct BandStar { var x, y, m: Double; var temp: Int; var ph, sf: Double }
    struct Meteor { var x, y, a, len, age, life: Double }
    var bgStars: [BgStar] = [], motes: [Mote] = [], band: [BandStar] = [], meteors: [Meteor] = []
    var nebRot: [(rot: Double, dr: Double)] = []

    static let ringRadius = 166.0
    /// Topic islands: centre x, centre y, radius, topic index.
    static let spotTable: [(dx: Double, dy: Double, r: Double, topic: Int)] = [(0, 0, 56, 0), (-66, -84, 44, 1), (24, -98, 46, 2), (90, -52, 44, 3), (100, 38, 44, 4), (56, 100, 44, 5),
                                                             (-28, 108, 46, 6), (-100, 64, 42, 7), (-110, -16, 44, 8), (-42, -32, 40, 1), (40, 22, 40, 6), (-8, 54, 36, 2), (54, -18, 34, 7)]

    /// Production starts empty and waits for a real vault graph; the prototype
    /// generator is only built when a preview/test asks for it explicitly.
    init(buildDemo: Bool = false) {
        // Restore the switches the user actually changed. Observers are not
        // called during initialization, so this does not write them back.
        labelsOn = WikiGraphSettings.stored(WikiGraphSettings.labels, default: true)
        allLabels = WikiGraphSettings.stored(WikiGraphSettings.allLabels, default: false)
        let nebulaPreference = WikiGraphSettings.stored(WikiGraphSettings.nebula, default: true)
        nebulaOn = nebulaPreference
        // Stored off: still greet the visit with the intro nebula, then fade.
        // Stored on (or never touched): it stays for the whole visit.
        autoFadeNebula = !nebulaPreference
        starsOn = WikiGraphSettings.stored(WikiGraphSettings.stars, default: true)
        cellsOn = WikiGraphSettings.stored(WikiGraphSettings.cells, default: true)
        if buildDemo {
            buildDemoGraph()
        } else {
            buildEmptyGraph()
        }
    }

    private func buildEmptyGraph() {
        spots = Self.spotTable.map { (dx: $0.0, dy: $0.1, r: $0.2, topic: $0.3) }
        var R = PM(11)
        topicPhase = spots.map { _ in R.next() * 6.28 }
        buildDust()
        buildCosmosData()
    }

    private func buildDemoGraph() {
        topics = wikiGraphTopics
        var R = PM(11)
        let spotsDef = Self.spotTable
        spots = spotsDef.map { (dx: $0.0, dy: $0.1, r: $0.2, topic: $0.3) }
        for (k, (dx, dy, r, ci)) in spotsDef.enumerated() {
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
                radius.append(rr); phase.append(ph); topic.append(ci); spot.append(k); core.append(isCore); degree.append(0)
                name.append(isCore ? coreNames[ci][i0 % coreNames[ci].count] : "")
                ids.append(rx.count - 1)
            }
            var seen = Set<Int>()
            for i in ids {
                let near = ids.map { j in (j, (rx[j] - rx[i]) * (rx[j] - rx[i]) + (ry[j] - ry[i]) * (ry[j] - ry[i])) }
                    .sorted { $0.1 < $1.1 }.dropFirst().prefix(3)
                for (j, d2) in near where i < j || !seen.contains(j * 100_000 + i) {
                    seen.insert(i * 100_000 + j); addEdge(i, j, sqrt(d2), 0, 0)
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
        let n = rx.count
        adjacency = Array(repeating: [], count: n)
        for e in ea.indices { degree[ea[e]] += 1; degree[eb[e]] += 1; adjacency[ea[e]].append(e); adjacency[eb[e]].append(e) }
        mass = degree.map { max(1, Double($0) / 4) }
        var order = Array(0..<n)
        order.sort { a, b in
            if (a == h) != (b == h) { return a == h }
            if core[a] != core[b] { return core[a] }
            if degree[a] != degree[b] { return degree[a] > degree[b] }
            return a < b
        }
        labelOrder = order
        for _ in 0..<n { depthZ.append(R.next() * 2 - 1); tf.append(0.5 + R.next() * 1.4); tp.append(R.next() * 6.28) }
        topicPhase = spots.map { _ in R.next() * 6.28 }
        fx = Array(repeating: 0, count: n); fy = fx; glow = fx; bright = Array(repeating: 1, count: n); brightTarget = bright
        nucX = (0..<n).map { _ in (rnd() - 0.5) * 14 }; nucY = (0..<n).map { _ in (rnd() - 0.5) * 14 }
        level = Array(repeating: 3, count: n)
        zOrder = Array(0..<n).sorted { depthZ[$0] < depthZ[$1] }
        for _ in 0..<900 {
            let a = R.next() * 6.283, rr = Self.ringRadius * (0.55 + 0.45 * sqrt(R.next())) + R.gauss() * 5
            let size = 0.4 + R.next() * 0.55
            let ti = R.next() < 0.72 ? -1 : Int(R.next() * 9)
            dA.append(a); dR.append(rr); dSize.append(size)
            dAlpha.append((0.22 + R.next() * 0.38) * max(0, 1 - max(0, rr - Self.ringRadius * 0.8) / (Self.ringRadius * 0.3)))
            dPh.append(R.next() * 6.28); dTopic.append(ti)
        }
        // welcome: arrival time by link distance from the hub
        var hop = Array(repeating: -1, count: n); hop[h] = 0
        var queue = [h], qi = 0
        while qi < queue.count {
            let i = queue[qi]; qi += 1
            for e in adjacency[i] { let o = ea[e] == i ? eb[e] : ea[e]; if hop[o] < 0 { hop[o] = hop[i] + 1; queue.append(o) } }
        }
        var W = PM(97)
        arrival = (0..<n).map { i in
            let hh = Double(hop[i] < 0 ? 6 : min(6, hop[i]))
            return i == h ? 0.2 : 0.42 + hh * 0.27 + W.next() * 0.55 + (core[i] ? -0.08 : 0)
        }
        app = Array(repeating: 0, count: n); arrived = Array(repeating: false, count: n)
        buildCosmosData()
    }

    // MARK: real vault graph

    func nodePath(_ i: Int) -> String {
        paths.indices.contains(i) ? paths[i] : ""
    }

    /// Replace the demo graph with a real vault graph. The cosmos textures and
    /// the 13 ambient islands stay; nodes/edges/topics are rebuilt in place.
    func load(graph: WikiGraphData) {
        resetGraphState()
        selected = nil
        focus = 0; focusTarget = 0
        rot = -0.55; spin = 0.38; panX = 0; panY = 0; t = 0; Z = 1
        zoomTarget = nil; lastTime = nil; drag = nil
        pointers.removeAll(); pointerOrder.removeAll(); pinch = nil
        pending = nil; pinched = false; lastTap = nil; labelRect = nil
        ti = 0; IE = 0; IB = 0; tagOpacity = 0
        labelAlpha = 0
        pulses = []; queued = []; ripples = []; beat = 0; nextBeat = 2.4
        meteors.removeAll()

        let palette = wikiGraphTopics
        var builtTopics: [WikiGraphTopic] = []
        for (i, topicName) in graph.topics.enumerated() {
            let spot = Self.spotTable[i % Self.spotTable.count]
            builtTopics.append(
                WikiGraphTopic(
                    name: topicName,
                    rgb: palette[spot.3].rgb,
                    count: graph.nodes.filter { $0.topic == topicName }.count
                )
            )
        }
        topics = builtTopics
        truncated = graph.truncated
        spotAlpha = Array(repeating: 0, count: Self.spotTable.count)
        for i in builtTopics.indices { spotAlpha[i % Self.spotTable.count] = 1 }

        let n = graph.nodes.count
        guard n > 0 else {
            buildDust()
            labelOrder = []
            app = []; arrival = []; arrived = []
            return
        }

        var R = PM(11)
        var topicIndex: [String: Int] = [:]
        for (i, topic) in builtTopics.enumerated() { topicIndex[topic.name] = i }
        var topicNodes = Array(repeating: [Int](), count: max(1, builtTopics.count))
        for (i, node) in graph.nodes.enumerated() {
            let ti = topicIndex[node.topic] ?? 0
            topicNodes[ti].append(i)
            paths.append(node.path)
            name.append(node.title)
            topic.append(ti)
            spot.append(ti % Self.spotTable.count)
            core.append(false)
            radius.append(0)
            phase.append(R.next() * 6.28)
            degree.append(0)
            mass.append(1)
            rx.append(0); ry.append(0); x.append(0); y.append(0); vx.append(0); vy.append(0)
        }

        // Core = the three busiest notes of each topic.
        for ids in topicNodes {
            let busiest = ids.sorted {
                graph.nodes[$0].degree == graph.nodes[$1].degree
                    ? graph.nodes[$0].path < graph.nodes[$1].path
                    : graph.nodes[$0].degree > graph.nodes[$1].degree
            }.prefix(3)
            for i in busiest { core[i] = true }
        }

        // Lay each topic out as a spiral inside its island; the core notes sit
        // close in, ranked among themselves (their walk order is arbitrary).
        // Topics beyond the 13 prototype islands share one but get their own
        // sub-centre, so two topics never sit exactly on top of each other.
        for (ti, ids) in topicNodes.enumerated() where !ids.isEmpty {
            let sp = Self.spotTable[ti % Self.spotTable.count]
            let ring = ti / Self.spotTable.count
            let subAngle = Double(ti) * 2.399963229728653
            let subRadius = ring == 0 ? 0.0 : sp.r * 0.46
            let cx = sp.dx + cos(subAngle) * subRadius
            let cy = sp.dy + sin(subAngle) * subRadius
            let scale = ring == 0 ? 1.0 : 0.55
            var coreRank = 0
            for (j, i) in ids.enumerated() {
                let angle = Double(j) * 2.399963229728653 + Double(ti) * 1.7
                let rr: Double
                if core[i] {
                    rr = (3.0 + Double(coreRank) * 1.4) * scale
                    coreRank += 1
                } else {
                    rr = max(2.0, sp.r * 0.92 * scale * sqrt((Double(j) + 0.5) / Double(ids.count)))
                }
                let nx = cx + cos(angle) * rr, ny = cy + sin(angle) * rr
                rx[i] = nx; ry[i] = ny; x[i] = nx; y[i] = ny
                radius[i] = core[i] ? max(1.6, 2.3 - Double(coreRank - 1) * 0.2) : 0.9 + R.next() * 0.6
            }
        }
        groups = topicNodes

        if let h = graph.hub, h < n {
            hub = h
            rx[h] = 6; ry[h] = -4; x[h] = 6; y[h] = -4; radius[h] = 4.6
        } else {
            hub = 0
        }

        for edge in graph.edges {
            let a = edge.a, b = edge.b
            guard a < n, b < n, a != b else { continue }
            let sameTopic = topic[a] == topic[b]
            let touchesHub = a == hub || b == hub
            let distance = max(20, hypot(rx[a] - rx[b], ry[a] - ry[b]))
            addEdge(a, b, distance, touchesHub ? 2 : (sameTopic ? 0 : 1),
                    sameTopic ? 0 : (R.next() - 0.5) * 0.5)
        }

        degree = Array(repeating: 0, count: n)
        adjacency = Array(repeating: [], count: n)
        for e in ea.indices {
            degree[ea[e]] += 1; degree[eb[e]] += 1
            adjacency[ea[e]].append(e); adjacency[eb[e]].append(e)
        }
        mass = degree.map { max(1, Double($0) / 4) }
        buildLabelOrder(hub: hub)

        for _ in 0..<n {
            depthZ.append(R.next() * 2 - 1)
            tf.append(0.5 + R.next() * 1.4)
            tp.append(R.next() * 6.28)
            glow.append(0)
            bright.append(1)
            nucX.append((rnd() - 0.5) * 14)
            nucY.append((rnd() - 0.5) * 14)
        }
        brightTarget = bright
        fx = Array(repeating: 0, count: n); fy = fx
        level = Array(repeating: 3, count: n)
        zOrder = Array(0..<n).sorted { depthZ[$0] < depthZ[$1] }

        // Welcome: arrival time by hop distance from the hub.
        var hop = Array(repeating: -1, count: n); hop[hub] = 0
        var queue = [hub], qi = 0
        while qi < queue.count {
            let i = queue[qi]; qi += 1
            for e in adjacency[i] {
                let o = ea[e] == i ? eb[e] : ea[e]
                if hop[o] < 0 { hop[o] = hop[i] + 1; queue.append(o) }
            }
        }
        var W = PM(97)
        arrival = (0..<n).map { i in
            let hh = Double(hop[i] < 0 ? 6 : min(6, hop[i]))
            return i == hub ? 0.2 : 0.42 + hh * 0.27 + W.next() * 0.55 + (core[i] ? -0.08 : 0)
        }
        app = Array(repeating: 0, count: n)
        arrived = Array(repeating: false, count: n)

        buildDust()
    }

    /// Refresh the data without losing where the user was looking.
    ///
    /// `load` rebuilds the spiral from scratch — positions start unrotated
    /// while the restored `rot` is not, so a plain reload made the graph
    /// jump and then glide back (device 2026-11-30, returning from a note).
    /// Keep every surviving note's anchor and live position, keyed by path:
    /// node order can change when notes are added or removed.
    func reload(graph: WikiGraphData) {
        let savedRot = rot, savedSpin = spin, savedPanX = panX, savedPanY = panY, savedZ = Z
        let savedT = t
        // The initial paint now opens with the welcome animation; a background
        // refresh that lands mid-intro must not snap it to the end. `ti == 99`
        // is the "no intro" sentinel (reload/skip/reduce-motion).
        let introRunning = ti < 99
        let savedTi = ti, savedIE = IE, savedIB = IB
        let savedTag = tagOpacity, savedLabel = labelAlpha
        let selectedPath = selected.flatMap { paths.indices.contains($0) ? paths[$0] : nil }
        var oldRx: [String: Double] = [:], oldRy: [String: Double] = [:]
        var oldX: [String: Double] = [:], oldY: [String: Double] = [:]
        for i in paths.indices {
            oldRx[paths[i]] = rx[i]; oldRy[paths[i]] = ry[i]
            oldX[paths[i]] = x[i]; oldY[paths[i]] = y[i]
        }
        load(graph: graph)
        rot = savedRot; spin = savedSpin
        panX = savedPanX; panY = savedPanY; Z = savedZ
        t = savedT
        for i in paths.indices {
            guard let ax = oldRx[paths[i]], let ay = oldRy[paths[i]],
                  let px = oldX[paths[i]], let py = oldY[paths[i]]
            else { continue }
            rx[i] = ax; ry[i] = ay
            x[i] = px; y[i] = py; vx[i] = 0; vy[i] = 0
        }
        // `load` derived each edge's rest length from the new spiral; with
        // the old anchors back those lengths would tug every node away.
        for e in ea.indices {
            rest[e] = max(20, hypot(rx[ea[e]] - rx[eb[e]], ry[ea[e]] - ry[eb[e]]))
        }
        if introRunning {
            ti = savedTi; IE = savedIE; IB = savedIB
            tagOpacity = savedTag; labelAlpha = savedLabel
        } else {
            ti = 99; IE = 1; IB = 1; tagOpacity = 1; labelAlpha = 1
            for i in app.indices { app[i] = 1; arrived[i] = true }
        }
        if let selectedPath, let index = paths.firstIndex(of: selectedPath) { select(index) }
    }

    private func resetGraphState() {
        rx = []; ry = []; x = []; y = []; vx = []; vy = []; fx = []; fy = []
        radius = []; phase = []; mass = []; depthZ = []
        topic = []; spot = []; core = []; name = []; degree = []; paths = []
        glow = []; tf = []; tp = []; bright = []; brightTarget = []; nucX = []; nucY = []
        ea = []; eb = []; rest = []; kind = []; bend = []
        adjacency = []; groups = []; zOrder = []
        truncated = false
        dA = []; dR = []; dSize = []; dAlpha = []; dPh = []; dTopic = []
    }

    private func buildLabelOrder(hub: Int) {
        var order = Array(0..<rx.count)
        order.sort { a, b in
            if (a == hub) != (b == hub) { return a == hub }
            if core[a] != core[b] { return core[a] }
            if degree[a] != degree[b] { return degree[a] > degree[b] }
            return a < b
        }
        labelOrder = order
    }

    private func buildDust() {
        var R = PM(41)
        for _ in 0..<900 {
            let a = R.next() * 6.283
            let rr = Self.ringRadius * (0.55 + 0.45 * sqrt(R.next())) + R.gauss() * 5
            let size = 0.4 + R.next() * 0.55
            let ti = R.next() < 0.72 ? -1 : Int(R.next() * 9)
            dA.append(a); dR.append(rr); dSize.append(size)
            dAlpha.append((0.22 + R.next() * 0.38) * max(0, 1 - max(0, rr - Self.ringRadius * 0.8) / (Self.ringRadius * 0.3)))
            dPh.append(R.next() * 6.28); dTopic.append(ti)
        }
    }

    private func addEdge(_ a: Int, _ b: Int, _ r: Double, _ k: Int, _ bd: Double) {
        ea.append(a); eb.append(b); rest.append(r); kind.append(k); bend.append(bd)
    }

    private func buildCosmosData() {
        var r = PM(77)
        nebRot = spots.map { _ in let rot = r.next() * 6.28, dr = (r.next() - 0.5) * 0.05; _ = r.next(); return (rot, dr) }
        for _ in 0..<1400 {
            let a = r.next() * 6.283, rr = sqrt(r.next()) * 330, m = pow(r.next(), 3.2)
            let temp = Int(pow(r.next(), 0.8) * Double(temps.count))
            let layer = r.next() < 0.6 ? 0.25 : (r.next() < 0.7 ? 0.45 : 0.7)
            bgStars.append(BgStar(a: a, rr: rr, m: m, temp: min(6, temp), layer: layer, ph: r.next() * 6.28, sf: 0.3 + r.next() * 1.6))
        }
        for _ in 0..<520 {
            let k = Int(r.next() * Double(spots.count)), a = r.next() * 6.28, rr = sqrt(r.next()) * spots[k].r * 1.1
            motes.append(Mote(k: k, ox: cos(a) * rr, oy: sin(a) * rr, ph: r.next() * 6.28, sp: 0.2 + r.next() * 0.5))
        }
        let tilt = -0.42
        for _ in 0..<2600 {
            let u = (r.next() * 2 - 1) * 360
            var g = 0.0; for _ in 0..<4 { g += r.next() }; g = (g - 2) / 2
            let v = g * 38 * (1 + 0.35 * sin(u * 0.012 + 1.3)) + sin(u * 0.009) * 22, m = pow(r.next(), 4.2)
            let temp = min(6, Int(pow(r.next(), 0.7) * Double(temps.count)))
            band.append(BandStar(x: u * cos(tilt) - v * sin(tilt), y: u * sin(tilt) + v * cos(tilt), m: m, temp: temp, ph: r.next() * 6.28, sf: 0.4 + r.next() * 1.8))
        }
    }

    // MARK: weights

    func wN(_ i: Int) -> Double { (1 + (tierWeight[Int(level[i])] - 1) * focus) * app[i] }
    func wE(_ e: Int) -> Double { min(wN(ea[e]), wN(eb[e])) }

    func levels(_ i: Int) {
        for j in level.indices { level[j] = topic[j] == topic[i] ? 2 : 3 }
        level[i] = 0
        var one: [Int] = []
        for e in adjacency[i] { let o = ea[e] == i ? eb[e] : ea[e]; if level[o] > 1 { level[o] = 1; one.append(o) } }
        for j in one { for e in adjacency[j] { let o = ea[e] == j ? eb[e] : ea[e]; if level[o] > 2 { level[o] = 2 } } }
    }

    func select(_ i: Int, focusOn: Bool = true) {
        if selected != i { selected = i }
        if focusOn { levels(i); focusTarget = 1 }
    }

    func clearSelection() {
        guard selected != nil else { return }
        selected = nil
        focusTarget = 0
        for j in level.indices { level[j] = 3 }
    }

    private func skipWelcome() {
        ti = 99; IE = 1; IB = 1; tagOpacity = 1
        for i in app.indices { app[i] = 1; arrived[i] = true }
    }

    // MARK: frame

    var originX: Double { Double(size.width) / 2 + panX }
    var originY: Double { Double(size.height) / 2 + 4 + panY }

    func advance(to now: Date) {
        let dt = min(0.05, now.timeIntervalSince(lastTime ?? now))
        lastTime = now
        guard dt > 0 else { return }
        welcome(dt)
        labelAlpha = smooth((ti - 2.8) / 0.7)
        // Only a stored-off nebula fades after the intro; a stored-on (or
        // never touched) one stays. The preference switch keeps showing the
        // stored value: the intro glow is a separate, non-published state.
        if autoFadeNebula, t > 5 {
            autoFadeNebula = false
        }
        focus += (focusTarget - focus) * min(1, dt * (reduceMotion ? 30 : 5.5))
        let k = min(1, dt * (reduceMotion ? 30 : 4))
        nebA += (((nebulaOn || autoFadeNebula) ? 1 : 0) - nebA) * k
        cellA += ((cellsOn ? 1 : 0) - cellA) * k
        starA += ((starsOn ? 1 : 0) - starA) * k
        for _ in 0..<3 { step(dt / 3) }
        life(dt)
        settle(dt)
    }

    private func welcome(_ dt: Double) {
        guard ti <= 6 else { return }
        ti += dt
        for i in app.indices {
            app[i] = smooth((ti - arrival[i]) / 0.6)
            if !arrived[i] && ti >= arrival[i] { arrived[i] = true; glow[i] = max(glow[i], i == hub ? 0.9 : 0.35 + rnd() * 0.25) }
        }
        IE = smooth((ti - 0.7) / 1.6); IB = smooth((ti - 0.1) / 2.2); tagOpacity = smooth((ti - 2.4) / 0.6)
        if ti > 6 {
            // Settle on the same sentinel `reload` uses, so "intro running"
            // is exactly `ti < 99` (a finished intro must not be mistaken
            // for an in-flight one when a refresh lands).
            ti = 99
            IE = 1; IB = 1; tagOpacity = 1
            for i in app.indices { app[i] = 1; arrived[i] = true }
        }
    }

    private func settle(_ dt: Double) {
        // The canvas is an infinite surface: a released pan stays where it
        // was put at every zoom. Only the explicit double-tap reset moves the
        // camera (pp 2026-11-30).
        guard let zt = zoomTarget else { return }
        let f = dt * 60
        Z += (zt - Z) * (1 - pow(1 - 0.14, f)); panX *= pow(0.86, f); panY *= pow(0.86, f)
        if abs(Z - zt) < 0.002 { Z = zt; zoomTarget = nil }
    }

    private func step(_ dt: Double) {
        t += dt
        let idle = reduceMotion ? 0 : 0.018
        rot += spin * dt; spin += (idle - spin) * min(1, dt * 0.8)
        let flow = reduceMotion ? 0.0 : 1.0, c = cos(rot), s = sin(rot)
        for i in rx.indices {
            let sp = spots[spot[i]], br = 1 + 0.03 * flow * sin(t * 0.8 + topicPhase[spot[i]])
            let lx = sp.dx + (rx[i] - sp.dx) * br, ly = sp.dy + (ry[i] - sp.dy) * br
            var tx = lx * c - ly * s, ty = lx * s + ly * c
            tx += flow * (1.5 * sin(ry[i] * 0.035 + t * 0.5) + 0.7 * sin(rx[i] * 0.06 - t * 0.37 + phase[i] * 0.3))
            ty += flow * (1.5 * cos(rx[i] * 0.035 + t * 0.43) + 0.7 * cos(ry[i] * 0.06 + t * 0.31 + phase[i] * 0.3))
            tx += flow * depthZ[i] * 2.2 * sin(t * 0.21); ty += flow * depthZ[i] * 1.4 * cos(t * 0.17)
            fx[i] = (tx - x[i]) * 0.05; fy[i] = (ty - y[i]) * 0.05
        }
        for e in ea.indices {
            let a = ea[e], b = eb[e], dx = x[b] - x[a], dy = y[b] - y[a], d = max(0.01, hypot(dx, dy))
            let k = kind[e] == 0 ? 0.45 : kind[e] == 2 ? 0.1 : 0.16, f = (d - rest[e]) * k / d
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

    // MARK: life (neuron-like firing, no travelling dots)

    func fire(_ i: Int, depth: Int, delay: Double = 0) {
        let ed = adjacency[i]; guard !ed.isEmpty else { return }
        let e = ed[Int(rnd() * Double(ed.count))], to = ea[e] == i ? eb[e] : ea[e], len = max(14, rest[e])
        queued.append(Pulse(e: e, from: i, to: to, dur: (1.4 + len / 40) * (0.8 + rnd() * 0.6), depth: depth, wait: delay, amp: 0.55 + rnd() * 0.45))
    }

    private func life(_ dt: Double) {
        guard !reduceMotion, !glow.isEmpty else { return }
        let decay = pow(0.18, dt), follow = min(1, dt * 2.2)
        for i in glow.indices {
            if rnd() < dt * 0.9 { brightTarget[i] = 0.62 + rnd() * 0.55 }
            bright[i] += (brightTarget[i] - bright[i]) * follow
            glow[i] *= decay
        }
        if ti >= 3.2 {
            if rnd() < dt * 2.2 { let i = Int(rnd() * Double(glow.count)); glow[i] = max(glow[i], 0.6 + rnd() * 0.4) }
            if rnd() < dt * 1.8 { fire(Int(rnd() * Double(glow.count)), depth: 0) }
            let calm = !dark && cellA < 0.5
            beat += dt
            if !calm && beat > nextBeat {
                beat = 0; nextBeat = 2.1 + rnd() * 1.6; glow[hub] = 1
                for j in 0..<(3 + Int(rnd() * 4)) { fire(hub, depth: 1, delay: Double(j) * 0.06 + rnd() * 0.12) }
            }
        }
        var k = queued.count - 1
        while k >= 0 { queued[k].wait -= dt; if queued[k].wait <= 0 { pulses.append(queued.remove(at: k)) }; k -= 1 }
        k = pulses.count - 1
        while k >= 0 {
            pulses[k].p += dt / pulses[k].dur
            let q = pulses[k]
            if q.p >= 0.55 && !q.hit { pulses[k].hit = true; glow[q.to] = min(1, glow[q.to] + 0.6 * q.amp) }
            if q.p >= 1 {
                if q.depth < 4 && rnd() < 0.42 - Double(q.depth) * 0.06 {
                    for _ in 0..<(rnd() < 0.18 ? 2 : 1) { fire(q.to, depth: q.depth + 1, delay: 0.12 + rnd() * 0.55) }
                }
                pulses.remove(at: k)
            }
            k -= 1
        }
        k = ripples.count - 1
        while k >= 0 {
            ripples[k].age += dt
            let r = ripples[k]
            if r.age > 1.4 { ripples.remove(at: k); k -= 1; continue }
            let rad = r.age * 140
            for i in x.indices {
                let dx = x[i] - r.x, dy = y[i] - r.y, d = hypot(dx, dy)
                if abs(d - rad) < 10 && d > 1 { let f = (1 - r.age / 1.4) * 0.3 / d; vx[i] += dx * f; vy[i] += dy * f }
            }
            k -= 1
        }
    }

    // MARK: touch (a touch becomes a drag only after it moves; a second finger turns it into a pinch)

    enum Drag { case node(i: Int, x: Double, y: Double), pan(px: Double, py: Double) }
    var drag: Drag?
    var pointers: [ObjectIdentifier: CGPoint] = [:], pointerOrder: [ObjectIdentifier] = []
    var pinch: (d0: Double, z0: Double, wx: Double, wy: Double)?
    var pending: (p: CGPoint, time: Date, hit: Int?)?
    var pinched = false, lastTap: Date?
    /// 选中标签在屏幕上的命中矩形（由画布每帧写入），以及点标签的回调。
    var labelRect: CGRect?
    /// 选中标签纸卡的文字宽度：贴合文字，最长 240（超出时中间截断）。
    var labelCardTextWidth: CGFloat = 0
    var onOpen: ((Int) -> Void)?
    @Published var hintHidden = false

    func hitTest(_ p: CGPoint) -> Int? {
        var best: Int?, bd = 18.0 * 18.0
        for i in rx.indices {
            let sx = originX + x[i] * Z, sy = originY + y[i] * Z
            let d = (sx - p.x) * (sx - p.x) + (sy - p.y) * (sy - p.y) - (core[i] || i == hub ? 60 : 0)
            if d < bd { bd = d; best = i }
        }
        return best
    }

    private func pinchState() -> (CGPoint, CGPoint)? {
        let ids = pointerOrder.filter { pointers[$0] != nil }
        guard ids.count >= 2, let a = pointers[ids[0]], let b = pointers[ids[1]] else { return nil }
        return (a, b)
    }

    func touchDown(_ id: ObjectIdentifier, _ p: CGPoint) {
        pointers[id] = p; pointerOrder.append(id)
        if !hintHidden { hintHidden = true }
        zoomTarget = nil
        if ti < 3 { ti = max(ti, 3); welcome(0.0001) }
        if let pr = pinchState() {
            let (a, b) = pr
            let mx = (Double(a.x) + Double(b.x)) / 2, my = (Double(a.y) + Double(b.y)) / 2
            // Remember the world point under the fingers: the pinch keeps it
            // there, so the graph grows around the pinch, not the screen.
            let wx = (mx - Double(size.width) / 2 - panX) / Z
            let wy = (my - Double(size.height) / 2 - panY) / Z
            pinch = (max(1, hypot(Double(b.x - a.x), Double(b.y - a.y))), Z, wx, wy)
            pending = nil; drag = nil; pinched = true
            return
        }
        pinched = false
        pending = (p, .now, hitTest(p))
    }

    private func commit() {
        guard let p = pending else { return }
        pending = nil
        if let i = p.hit {
            drag = .node(i: i, x: (p.p.x - originX) / Z, y: (p.p.y - originY) / Z); select(i)
        } else {
            // Infinite canvas: one finger on empty space always pans, at any
            // zoom; at or below fit the settle then eases it back to centre.
            drag = .pan(px: p.p.x, py: p.p.y)
        }
    }

    func touchMove(_ id: ObjectIdentifier, _ p: CGPoint) {
        guard pointers[id] != nil else { return }
        pointers[id] = p
        if let pc = pinch, let pr = pinchState() {
            let (a, b) = pr
            let mx = (Double(a.x) + Double(b.x)) / 2, my = (Double(a.y) + Double(b.y)) / 2
            let z = min(8, max(0.12, pc.z0 * hypot(Double(b.x - a.x), Double(b.y - a.y)) / pc.d0))
            // Keep the anchor under the (moving) midpoint: scale changes
            // around the fingers and two-finger pan stays 1:1 with them.
            Z = z
            panX = mx - Double(size.width) / 2 - pc.wx * z
            panY = my - Double(size.height) / 2 - pc.wy * z
            return
        }
        if pinched { return }
        if let pd = pending { if hypot(p.x - pd.p.x, p.y - pd.p.y) < 6 { return }; commit() }
        switch drag {
        case .node(let i, _, _):
            drag = .node(i: i, x: (p.x - originX) / Z, y: (p.y - originY) / Z)
        case .pan(let px, let py):
            panX += p.x - px; panY += p.y - py; drag = .pan(px: p.x, py: p.y)
        case nil: break
        }
    }

    func touchUp(_ id: ObjectIdentifier) {
        pointers[id] = nil; pointerOrder.removeAll { $0 == id }
        if let pd = pending, !pinched, Date.now.timeIntervalSince(pd.time) < 0.4 {   // a tap
            if let rect = labelRect, rect.contains(pd.p), let sel = selected {
                // Tapping the selected note's card label opens it, even though
                // the UIKit touch layer owns the touch.
                onOpen?(sel)
            } else if let i = pd.hit {
                select(i); glow[i] = 1
                if !reduceMotion { for k in 0..<4 { fire(i, depth: 1, delay: Double(k) * 0.05) } }
            } else {
                clearSelection()
                if let lt = lastTap, Date.now.timeIntervalSince(lt) < 0.32 { zoomTarget = 1; lastTap = nil }
                else {
                    lastTap = .now
                    if !reduceMotion && Z < 1.3 { ripples.append(((pd.p.x - originX) / Z, (pd.p.y - originY) / Z, 0)) }
                }
            }
        }
        pending = nil
        if pointers.count < 2 { pinch = nil }
        if pointers.isEmpty { drag = nil; pinched = false }
    }

    func displayName(_ i: Int) -> String { name[i].isEmpty ? "\(topics[topic[i]].name) · 笔记 \(i)" : name[i] }

    /// Deduplicated neighbours of one note, sorted by name.
    func linkedNotes(_ i: Int) -> [Int] {
        var seen = Set<Int>()
        var result: [Int] = []
        for e in adjacency[i] {
            let o = ea[e] == i ? eb[e] : ea[e]
            if seen.insert(o).inserted { result.append(o) }
        }
        return result.sorted {
            displayName($0).localizedStandardCompare(displayName($1)) == .orderedAscending
        }
    }
    var selectedLinks: Int { selected.map { adjacency[$0].count } ?? 0 }
    var noteCount: Int { rx.count }
    var edgeCount: Int { ea.count }
    func nodeColor(_ i: Int) -> RGB { i == hub ? (dark ? hubDarkStar : hubLight) : (dark ? topics[topic[i]].dark : topics[topic[i]].rgb) }
}

// MARK: - Texture cache

final class WikiGraphTextures {
    static let shared = WikiGraphTextures()
    private var core: [RGB: CGImage] = [:], soft: [RGB: CGImage] = [:], cells: [RGB: CGImage] = [:]
    private(set) lazy var nebulae: [CGImage] = {
        WikiGraphSim.spotTable.enumerated().map { k, sp in Bake.nebula(wikiGraphTopics[sp.3].dark, seed: Double(k + 3)) }
    }()
    private(set) lazy var stains: [CGImage] = {
        WikiGraphSim.spotTable.enumerated().map { k, sp in Bake.nebula(wikiGraphTopics[sp.3].rgb, seed: Double(k + 31), size: 160) }
    }()
    private(set) lazy var galaxy: [CGImage] = [Bake.nebula(RGB(120, 96, 200), seed: 51, size: 220),
                                                Bake.nebula(RGB(70, 120, 190), seed: 52, size: 220),
                                                Bake.nebula(RGB(190, 90, 120), seed: 53, size: 220)]
    private(set) lazy var dust: [CGImage] = [Bake.dustLane(seed: 61), Bake.dustLane(seed: 62)]
    func star(_ c: RGB) -> CGImage { if let i = core[c] { return i }; let i = Bake.sprite(c, soft: false); core[c] = i; return i }
    func bloom(_ c: RGB) -> CGImage { if let i = soft[c] { return i }; let i = Bake.sprite(c, soft: true); soft[c] = i; return i }
    func cell(_ c: RGB) -> CGImage { if let i = cells[c] { return i }; let i = Bake.cell(c); cells[c] = i; return i }
}

// MARK: - Rendering

private struct Painter {
    let sim: WikiGraphSim
    var ctx: GraphicsContext
    let tex = WikiGraphTextures.shared
    var resolved: [ObjectIdentifier: GraphicsContext.ResolvedImage] = [:]

    mutating func img(_ cg: CGImage) -> GraphicsContext.ResolvedImage {
        let k = ObjectIdentifier(cg)
        if let r = resolved[k] { return r }
        let r = ctx.resolve(Image(decorative: cg, scale: 1)); resolved[k] = r; return r
    }

    mutating func sprite(_ cg: CGImage, _ cx: Double, _ cy: Double, _ half: Double, _ alpha: Double, blend: GraphicsContext.BlendMode? = nil) {
        guard alpha > 0.003, half > 0 else { return }
        let r = img(cg)
        var c = ctx; c.opacity = min(1, alpha); if let b = blend { c.blendMode = b }
        c.draw(r, in: CGRect(x: cx - half, y: cy - half, width: half * 2, height: half * 2))
    }

    mutating func texture(_ cg: CGImage, _ cx: Double, _ cy: Double, _ size: Double, _ angle: Double, _ alpha: Double, blend: GraphicsContext.BlendMode) {
        guard alpha * sim.IB > 0.003 else { return }
        let r = img(cg)
        var c = ctx; c.opacity = min(1, alpha * sim.IB); c.blendMode = blend
        c.translateBy(x: cx, y: cy); c.rotate(by: .radians(angle))
        c.draw(r, in: CGRect(x: -size / 2, y: -size / 2, width: size, height: size))
    }

    func line(_ a: CGPoint, _ b: CGPoint) -> Path { var p = Path(); p.move(to: a); p.addLine(to: b); return p }
    func pt(_ i: Int) -> CGPoint { CGPoint(x: sim.x[i], y: sim.y[i]) }

    /// A connection that warms and cools, brighter on the side that fired. No travelling head.
    func pulse(_ q: WikiGraphSim.Pulse, _ pc: RGB, width: Double, alpha: Double) {
        let p = min(1, q.p), w = min(sim.wN(q.from), sim.wN(q.to))
        let env = pow(sin(.pi * p), 1.6) * q.amp * w * alpha
        guard env > 0.02 else { return }
        let a = pt(q.from), b = pt(q.to), lean = 0.25 + 0.5 * p
        let g = Gradient(stops: [.init(color: pc.color(0.42 * env * (1 - p * 0.6)), location: 0),
                                 .init(color: pc.color(0.5 * env), location: lean),
                                 .init(color: pc.color(0.16 * env * (0.4 + p)), location: 1)])
        let path = line(a, b), sh = GraphicsContext.Shading.linearGradient(g, startPoint: a, endPoint: b)
        ctx.stroke(path, with: sh, style: StrokeStyle(lineWidth: width * 1.1, lineCap: .round))
        var c = ctx; c.opacity = 0.22
        c.stroke(path, with: sh, style: StrokeStyle(lineWidth: width * 3.6, lineCap: .round))
    }

    // MARK: dark: the cosmos

    mutating func drawCosmos(size: CGSize) {
        let s = sim, X = s.originX, Y = s.originY, Z = s.Z, t = s.t, rm = s.reduceMotion
        let c = cos(s.rot), sn = sin(s.rot)
        let zh = pow(Z, -0.6), zc = pow(Z, -0.3), zl = 1 / sqrt(Z), gas = s.nebA / (1 + (Z - 1) * 0.7), fd = 1 - 0.45 * s.focus
        let full = CGRect(origin: .zero, size: size), R = max(size.width, size.height) * 0.75
        ctx.fill(Path(full), with: .radialGradient(Gradient(stops: [.init(color: Color(red: 11 / 255, green: 10 / 255, blue: 20 / 255), location: 0),
                                                                    .init(color: Color(red: 6 / 255, green: 6 / 255, blue: 11 / 255), location: 0.55),
                                                                    .init(color: Color(red: 2 / 255, green: 2 / 255, blue: 4 / 255), location: 1)]),
                                                   center: CGPoint(x: X, y: Y), startRadius: 0, endRadius: R))
        let base = ctx
        let clear = (1 - s.nebA) * s.IB
        // The star field is a sky, not part of the graph: draw it in screen
        // space so panning or zooming out never reveals its edge.
        let skySpan = hypot(size.width, size.height)
        let skyScale = skySpan / 660
        let bandScale = skySpan / 720
        let cx = Double(size.width) / 2, cy = Double(size.height) / 2 + 4
        ctx.blendMode = .plusLighter
        // far stars turn slower than the graph: parallax depth
        for st in s.bgStars {
            let a = st.a + s.rot * st.layer
            let tw = rm ? 1 : 0.7 + 0.3 * sin(t * st.sf + st.ph) * sin(t * st.sf * 0.37 + st.ph * 2.1)
            sprite(tex.star(temps[st.temp]),
                   cx + cos(a) * st.rr * (1 + st.layer * 0.08) * skyScale,
                   cy + sin(a) * st.rr * 0.92 * skyScale,
                   1.2 + st.m * 7,
                   (0.18 + st.m * 0.82) * tw * (0.5 + st.layer) * s.IB * s.starA)
        }
        // clear sky: a band of countless tiny stars, and now and then a meteor
        if clear > 0.01 {
            let br = s.rot * 0.35, cb = cos(br), sb = sin(br)
            for p in s.band {
                let tw = rm ? 1 : 0.65 + 0.35 * sin(t * p.sf + p.ph)
                sprite(tex.star(temps[p.temp]),
                       cx + (p.x * cb - p.y * sb) * bandScale,
                       cy + (p.x * sb + p.y * cb) * bandScale,
                       0.55 + p.m * 4.2,
                       clear * (0.12 + p.m * 0.88) * tw * s.starA)
            }
            if !rm && s.starsOn {
                if rnd() < 0.0025 && s.meteors.count < 2 {
                    s.meteors.append(.init(x: (rnd() - 0.5) * 300, y: -150 + rnd() * 120, a: -0.5 - rnd() * 0.6, len: 60 + rnd() * 80, age: 0, life: 0.9 + rnd() * 0.6))
                }
                var k = s.meteors.count - 1
                while k >= 0 {
                    s.meteors[k].age += 1 / 60
                    let m = s.meteors[k]
                    if m.age > m.life { s.meteors.remove(at: k); k -= 1; continue }
                    let pr = m.age / m.life
                    let hx = cx + (m.x + cos(m.a) * pr * 260) * bandScale
                    let hy = cy + (m.y - sin(m.a) * pr * 260) * bandScale
                    let tx = hx + cos(m.a) * m.len * bandScale
                    let ty = hy + sin(m.a) * m.len * bandScale
                    let al = clear * sin(.pi * pr) * s.starA
                    let g = Gradient(stops: [.init(color: .white.opacity(0.9 * al), location: 0),
                                             .init(color: RGB(190, 210, 255).color(0.35 * al), location: 0.25),
                                             .init(color: RGB(190, 210, 255).color(0), location: 1)])
                    ctx.stroke(line(CGPoint(x: hx, y: hy), CGPoint(x: tx, y: ty)), with: .linearGradient(g, startPoint: CGPoint(x: hx, y: hy), endPoint: CGPoint(x: tx, y: ty)),
                               style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                    k -= 1
                }
            }
        }
        ctx.translateBy(x: X, y: Y); ctx.scaleBy(x: Z, y: Z)
        // galactic gas, each topic's breathing nebula, and dust lanes cutting dark veins through them
        if s.nebA > 0.01 {
            let big: [(Double, Double, Double, Double)] = [(520, 0, 0.004, 0.55), (460, 2, -0.006, 0.45), (380, 4, 0.008, 0.35)]
            for (k, b) in big.enumerated() {
                texture(tex.galaxy[k], 0, 0, b.0, b.1 + t * b.2 + s.rot * 0.5, b.3 * gas * fd * (rm ? 1 : 0.9 + 0.1 * sin(t * 0.13 + b.1)), blend: .plusLighter)
            }
            for (k, sp) in s.spots.enumerated() {
                let px = sp.dx * c - sp.dy * sn, py = sp.dx * sn + sp.dy * c, br = rm ? 1 : 1 + 0.04 * sin(t * 0.8 + s.topicPhase[k])
                texture(tex.nebulae[k], px, py, sp.r * 3.4 * br, s.nebRot[k].rot + s.rot + t * s.nebRot[k].dr, 0.5 * gas * fd * s.spotAlpha[k], blend: .plusLighter)
            }
            let dl: [(Double, Double, Double)] = [(420, 0.6, 0.005), (300, 2.4, -0.007)]
            for (k, d) in dl.enumerated() { texture(tex.dust[k], 0, 0, d.0, d.1 + t * d.2 + s.rot * 0.7, 0.75 * s.nebA * (0.6 + 0.4 * gas), blend: .normal) }
        }
        // filaments: faint and additive, so dense regions build up light naturally
        var mesh: [Int: Path] = [:]
        for e in s.ea.indices where s.kind[e] == 0 {
            let key = s.topic[s.ea[e]] * 2 + (s.wE(e) > 0.75 ? 1 : 0)
            mesh[key, default: Path()].move(to: pt(s.ea[e])); mesh[key]!.addLine(to: pt(s.eb[e]))
        }
        do {
            var c2 = ctx; c2.opacity = s.IE
            for (key, path) in mesh {
                let col = s.topics[key / 2].dark, lit = key % 2 == 1
                let al = lit ? 0.11 + 0.1 * s.focus : 0.11 * (1 - 0.85 * s.focus)
                if clear > 0.01 { c2.stroke(path, with: .color(col.color(al * 0.28 * clear)), lineWidth: 2.4 * zl) }
                c2.stroke(path, with: .color(col.color(al * (1 + 0.6 * clear))), lineWidth: 0.45 * zl)
            }
            for e in s.ea.indices where s.kind[e] != 0 {
                let ew = s.wE(e); if ew < 0.12 && s.focus > 0.9 { continue }
                let a = s.ea[e], b = s.eb[e], pa = pt(a), pb = pt(b)
                var c3 = ctx; c3.opacity = ew * s.IE
                let g = Gradient(stops: [.init(color: s.nodeColor(a).color(0.09), location: 0), .init(color: RGB(200, 210, 255).color(0.03), location: 0.5), .init(color: s.nodeColor(b).color(0.09), location: 1)])
                var p = Path(); p.move(to: pa)
                let mx = (pa.x + pb.x) / 2, my = (pa.y + pb.y) / 2, bd = s.bend[e]
                p.addQuadCurve(to: pb, control: CGPoint(x: mx - (pb.y - pa.y) * bd, y: my + (pb.x - pa.x) * bd))
                c3.stroke(p, with: .linearGradient(g, startPoint: pa, endPoint: pb), lineWidth: 0.35 * zl)
            }
            // the selected note's links glow
            if let sel = s.selected {
                let sc = s.nodeColor(sel), ps = pt(sel)
                for e in s.adjacency[sel] {
                    let o = s.ea[e] == sel ? s.eb[e] : s.ea[e], po = pt(o)
                    let g = Gradient(colors: [sc.color(0.32 + 0.3 * s.focus), sc.color(0.02 + 0.1 * s.focus)])
                    c2.stroke(line(ps, po), with: .linearGradient(g, startPoint: ps, endPoint: po), lineWidth: 0.7 * zl)
                }
            }
        }
        // cytoplasm motes stream along a slow flow field inside each topic
        if !rm && s.nebA > 0.01 {
            for m in s.motes {
                let sp = s.spots[m.k], ox = m.ox + sin(t * m.sp + m.ph + m.oy * 0.05) * 6, oy = m.oy + cos(t * m.sp * 0.8 + m.ph + m.ox * 0.05) * 6
                let br = 1 + 0.04 * sin(t * 0.8 + s.topicPhase[m.k]), lx = sp.dx + ox * br, ly = sp.dy + oy * br
                sprite(tex.bloom(wikiGraphTopics[sp.topic].dark), lx * c - ly * sn, lx * sn + ly * c, 1.6 * zc, (0.12 + 0.1 * sin(t * 1.7 + m.ph)) * gas * fd * s.spotAlpha[m.k])
            }
        }
        // firing
        for q in s.pulses { pulse(q, q.from == s.hub ? hubDarkStar : s.topics[s.topic[q.from]].dark, width: 1.1 * zl, alpha: 1) }
        // notes as stars: bloom + crisp core, scintillating; the brightest carry diffraction spikes; up close a clean disc
        let crisp = min(1, max(0, (Z - 1.15) / 1.2))
        for i in s.rx.indices {
            let w = s.wN(i); if w < 0.03 { continue }
            let nc = s.nodeColor(i), b = s.bright[i] * (0.78 + 0.22 * s.depthZ[i]), g = s.glow[i], isHub = i == s.hub
            let base = s.radius[i] * (isHub ? 1.15 : 1) * (1 + 0.3 * g) * (i == s.selected ? 1.5 : 1)
            let coreR = base * zc, halo = base * (s.core[i] || isHub ? 8 : 4.6) * (1 + 1.2 * g) * zh
            sprite(tex.bloom(nc), s.x[i], s.y[i], halo, min(1, (0.13 + 0.14 * b) * (0.7 + 1.1 * g)) * w)
            sprite(tex.star(nc), s.x[i], s.y[i], coreR * 4.6 * (1 - 0.35 * crisp), min(1, 0.66 * b + 0.45 * g) * w)
            if crisp > 0 {
                let r0 = coreR * 0.95
                var cd = ctx; cd.opacity = crisp * w * min(1, 0.55 + 0.4 * b + 0.3 * g)
                cd.fill(Path(ellipseIn: CGRect(x: s.x[i] - r0, y: s.y[i] - r0, width: r0 * 2, height: r0 * 2)), with: .color(nc.color()))
                cd.fill(Path(ellipseIn: CGRect(x: s.x[i] - r0 * 0.12 - r0 * 0.42, y: s.y[i] - r0 * 0.12 - r0 * 0.42, width: r0 * 0.84, height: r0 * 0.84)), with: .color(.white.opacity(0.9)))
            }
            if s.core[i] || isHub || g > 0.5 {
                let L = (isHub ? 26 : s.core[i] ? 13 : 9) * (0.6 + 0.6 * g + 0.2 * b) * zh, al = (isHub ? 0.5 : 0.28) * (0.6 + 0.8 * g) * b * w
                let dirs: [(Double, Double)] = [(1, 0), (0, 1), (0.7, 0.7), (-0.7, 0.7)]
                for (ux, uy) in dirs.prefix(isHub || g > 0.7 ? 4 : 2) {
                    let sl = (ux != 0 && uy != 0) ? L * 0.45 : L
                    let a = CGPoint(x: s.x[i] - ux * sl, y: s.y[i] - uy * sl), bpt = CGPoint(x: s.x[i] + ux * sl, y: s.y[i] + uy * sl)
                    let gr = Gradient(stops: [.init(color: nc.color(0), location: 0), .init(color: .white.opacity(al), location: 0.5), .init(color: nc.color(0), location: 1)])
                    ctx.stroke(line(a, bpt), with: .linearGradient(gr, startPoint: a, endPoint: bpt), lineWidth: 0.55 * zl)
                }
            }
        }
        // ripples: a faint shockwave of light
        for r in s.ripples {
            let k = r.age / 1.4, rad = r.age * 140
            ctx.stroke(Path(ellipseIn: CGRect(x: r.x - rad, y: r.y - rad, width: rad * 2, height: rad * 2)),
                       with: .color(RGB(200, 215, 255).color(0.22 * (1 - k) * (1 - k))), lineWidth: 1.4 * (1 - k) + 0.3)
        }
        // soft vignette, in screen space
        var v = base; v.blendMode = .normal
        v.fill(Path(full), with: .radialGradient(Gradient(colors: [.black.opacity(0), .black.opacity(0.55)]),
                                                 center: CGPoint(x: size.width / 2, y: size.height / 2),
                                                 startRadius: min(size.width, size.height) * 0.35, endRadius: max(size.width, size.height) * 0.72))
        drawLabels(base, size: size)
    }

    /// 渐进式节点标签（屏幕空间）：hub / 核心 / 高度数优先；<1.2× 只画核心且
    /// 最多 30 个，1.2× 起补到 60 个，**2× 起取消上限**（只受重叠和视口约束）。
    /// 「全部标签」开关（默认关）再取消缩放/优先级/重叠过滤：不论缩放都画每个
    /// 节点的标签，仍跳过未出现和屏幕外的节点。字号默认 8pt；全部标签模式在
    /// 正常缩放下更密，<1.2× 用 6pt、<2× 用 7pt，放大后回到 8pt。
    mutating func drawLabels(_ base: GraphicsContext, size: CGSize) {
        let s = sim
        guard s.labelsOn else { return }
        let showAll = s.allLabels
        // Past 2× the user is zooming in to read names: drop the cap and let
        // the viewport decide (overlaps still yield to higher priority).
        let cap = showAll || s.Z >= 2.0 ? Int.max : (s.Z >= 1.2 ? 60 : 30)
        // All-labels at normal zoom is dense: smaller type keeps the overview
        // harmonious, then it grows back to the normal 8pt as you zoom in.
        let pointSize: CGFloat = showAll
            ? (s.Z < 1.2 ? 6 : (s.Z < 2.0 ? 7 : 8))
            : 8
        let baseFont = UIFont(name: "AnthropicSansMobileVariable-TextRegular", size: pointSize)
            ?? UIFont.systemFont(ofSize: pointSize)
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: baseFont)
        let alpha = s.labelAlpha
        guard alpha > 0.02 else { return }
        let color = s.dark ? Color.white.opacity(0.82 * alpha) : Color(white: 0.12).opacity(0.75 * alpha)
        // Keep canvas labels clear of the selected note's paper card.
        var occupied: [CGRect] = []
        if let card = s.labelRect { occupied.append(card) }
        var drawn = 0
        for i in s.labelOrder {
            if drawn >= cap { break }
            if i == s.selected { continue }
            let isCore = s.core[i] || i == s.hub
            if !showAll, s.Z < 1.2, !isCore { break }
            if s.app[i] < 0.4 { continue }
            if !showAll, s.wN(i) < 0.06 { continue }
            let sx = CGFloat(s.originX + s.x[i] * s.Z), sy = CGFloat(s.originY + s.y[i] * s.Z)
            let margin: CGFloat = 40
            if showAll || s.Z >= 1.2,
               sx < -margin || sx > size.width + margin || sy < -margin || sy > size.height + margin { continue }
            var name = s.displayName(i)
            if name.count > 14 { name = String(name.prefix(13)) + "…" }
            let width = (name as NSString).size(withAttributes: [.font: font]).width
            let origin = CGPoint(x: sx + 5, y: sy + 4)
            let rect = CGRect(x: origin.x - 2, y: origin.y - 2, width: width + 8, height: font.lineHeight + 4)
            if rect.maxX < 0 || rect.minX > size.width || rect.maxY < 0 || rect.minY > size.height { continue }
            if !showAll, occupied.contains(where: { $0.intersects(rect) }) { continue }
            if !showAll { occupied.append(rect) }
            var canvas = base
            // Only the dark starfield needs a halo; the light paper reads fine.
            if s.dark {
                canvas.addFilter(.shadow(color: .black.opacity(0.8), radius: 1.4, x: 0, y: 0.5))
            }
            let text = canvas.resolve(Text(name).font(WikiStyle.font(pointSize)).foregroundColor(color))
            canvas.draw(text, at: origin, anchor: .topLeading)
            drawn += 1
        }
    }

    // MARK: light: cells, or clear dots

    mutating func drawLight(size: CGSize) {
        let s = sim, Z = s.Z, t = s.t, rm = s.reduceMotion
        let base = ctx
        ctx.translateBy(x: s.originX, y: s.originY); ctx.scaleBy(x: Z, y: Z)
        // stain: each topic sits in a soft wash of its own dye
        if s.cellA > 0.01 {
            for (k, sp) in s.spots.enumerated() {
                let px = sp.dx * cos(s.rot) - sp.dy * sin(s.rot), py = sp.dx * sin(s.rot) + sp.dy * cos(s.rot)
                let br = rm ? 1 : 1 + 0.035 * sin(t * 0.8 + s.topicPhase[k])
                texture(tex.stains[k], px, py, sp.r * 3.1 * br, Double(k) * 1.3 + s.rot, 0.32 * (1 - 0.5 * s.focus) * s.cellA * s.spotAlpha[k], blend: .multiply)
            }
        }
        if s.cellA < 0.99 {   // calm pastel washes for the clear-dot look
            var c = ctx; c.opacity = s.IB
            for (k, sp) in s.spots.enumerated() {
                let px = sp.dx * cos(s.rot) - sp.dy * sin(s.rot), py = sp.dx * sin(s.rot) + sp.dy * cos(s.rot)
                let R0 = sp.r * 1.7 * (rm ? 1 : 1 + 0.04 * sin(t * 0.8 + s.topicPhase[k])), col = wikiGraphTopics[sp.topic].rgb
                let a = (1 - s.cellA) * (1 - 0.5 * s.focus) * s.spotAlpha[k]
                c.fill(Path(ellipseIn: CGRect(x: px - R0, y: py - R0, width: R0 * 2, height: R0 * 2)),
                       with: .radialGradient(Gradient(stops: [.init(color: col.color(0.11 * a), location: 0), .init(color: col.color(0.04 * a), location: 0.6), .init(color: col.color(0), location: 1)]),
                                             center: CGPoint(x: px, y: py), startRadius: 0, endRadius: R0))
            }
        }
        // mesh per topic, multiplied like dye
        var mesh: [Int: Path] = [:]
        for e in s.ea.indices where s.kind[e] == 0 {
            let key = s.topic[s.ea[e]] * 2 + (s.wE(e) > 0.75 ? 1 : 0)
            mesh[key, default: Path()].move(to: pt(s.ea[e])); mesh[key]!.addLine(to: pt(s.eb[e]))
        }
        do {
            var c = ctx; c.opacity = s.IE; c.blendMode = .multiply
            for (key, path) in mesh {
                let lit = key % 2 == 1
                c.stroke(path, with: .color(s.topics[key / 2].rgb.color(lit ? 0.3 + 0.15 * s.focus : 0.3 * (1 - 0.85 * s.focus))), lineWidth: 0.42)
            }
        }
        for e in s.ea.indices where s.kind[e] == 1 {
            let ew = s.wE(e); if ew < 0.12 && s.focus > 0.9 { continue }
            let a = s.ea[e], b = s.eb[e], pa = pt(a), pb = pt(b)
            var c = ctx; c.opacity = ew * s.IE
            var p = Path(); p.move(to: pa)
            let mx = (pa.x + pb.x) / 2, my = (pa.y + pb.y) / 2, bd = s.bend[e]
            p.addQuadCurve(to: pb, control: CGPoint(x: mx - (pb.y - pa.y) * bd, y: my + (pb.x - pa.x) * bd))
            c.stroke(p, with: .linearGradient(Gradient(colors: [s.nodeColor(a).color(0.16), s.nodeColor(b).color(0.16)]), startPoint: pa, endPoint: pb), lineWidth: 0.3)
        }
        if let sel = s.selected {   // selected note's links, drawn darker
            var c = ctx; c.opacity = s.IE
            let sc = s.nodeColor(sel), ps = pt(sel)
            for e in s.adjacency[sel] {
                let o = s.ea[e] == sel ? s.eb[e] : s.ea[e], po = pt(o)
                c.stroke(line(ps, po), with: .linearGradient(Gradient(colors: [sc.color(0.38 + 0.25 * s.focus), sc.color(0.04 + 0.12 * s.focus)]), startPoint: ps, endPoint: po), lineWidth: 0.6)
            }
        }
        // dust ring
        let dr = s.rot * 0.85
        for i in s.dA.indices {
            let a = s.dA[i] + dr + (rm ? 0 : sin(t * 0.3 + s.dPh[i]) * 0.004), tw = rm ? 1 : 0.75 + 0.25 * sin(t * 1.2 + s.dPh[i] * 3)
            let col = s.dTopic[i] < 0 ? dustGray : wikiGraphTopics[s.dTopic[i]].rgb, r = s.dSize[i]
            let cx = cos(a) * s.dR[i], cy = sin(a) * s.dR[i]
            ctx.fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)), with: .color(col.color(s.dAlpha[i] * tw * s.IB)))
        }
        for r in s.ripples {
            let rad = r.age * 150
            ctx.stroke(Path(ellipseIn: CGRect(x: r.x - rad, y: r.y - rad, width: rad * 2, height: rad * 2)),
                       with: .color(RGB(120, 110, 100).color(0.22 * (1 - r.age / 1.1))), lineWidth: 0.8)
        }
        // firing: cells warm their links; clear dots just get a faint ink line
        if s.cellA > 0.01 {
            for q in s.pulses { pulse(q, q.from == s.hub ? hubLight : s.topics[s.topic[q.from]].rgb, width: 1, alpha: s.cellA) }
        }
        if s.cellA < 0.99 {
            for q in s.pulses {
                let env = pow(sin(.pi * min(1, q.p)), 2) * q.amp * min(s.wN(q.from), s.wN(q.to)) * (1 - s.cellA)
                guard env > 0.02 else { continue }
                let col = (q.from == s.hub ? hubLight : s.topics[s.topic[q.from]].rgb).scaled(0.62)
                ctx.stroke(line(pt(q.from), pt(q.to)), with: .color(col.color(0.22 * env)), style: StrokeStyle(lineWidth: 0.6, lineCap: .round))
            }
        }
        // notes: living cells, far ones first, or clear flat dots
        for i in s.zOrder where i != s.hub {
            let w = s.wN(i); if w < 0.03 { continue }
            let nc = s.topics[s.topic[i]].rgb, g = s.glow[i], sel = i == s.selected
            let tw = rm ? 0 : sin(t * s.tf[i] + s.tp[i]) * 0.5 + sin(t * s.tf[i] * 2.3 + s.tp[i] * 1.7) * 0.5
            if s.cellA > 0.01 {
                let rad = s.radius[i] * 2.25 * (1 + 0.14 * s.depthZ[i]) * (1 + 0.04 * tw) * (1 + 0.22 * g) * (sel ? 1.45 : 1)
                if g > 0.05 {
                    let hr = rad * 2.6
                    var c = ctx; c.opacity = s.cellA
                    c.fill(Path(ellipseIn: CGRect(x: s.x[i] - hr, y: s.y[i] - hr, width: hr * 2, height: hr * 2)),
                           with: .radialGradient(Gradient(colors: [nc.color(0.3 * g), nc.color(0)]), center: pt(i), startRadius: rad * 0.4, endRadius: hr))
                }
                let al = min(1, (0.78 + 0.22 * s.depthZ[i]) * (0.88 + 0.12 * s.bright[i]) + 0.4 * g) * w
                drawCell(i, rad, nc, nc.scaled(0.62), al * s.cellA)
            }
            if s.cellA < 0.99 {
                drawDot(i, s.radius[i] * (1 + 0.1 * s.depthZ[i]) * (1 + 0.03 * tw) * (sel ? 1.5 : 1), nc, min(1, 0.78 + 0.22 * s.bright[i]) * w * (1 - s.cellA), g * 0.8)
            }
        }
        let h = s.hub, hr = s.radius[h] * 2.1 * (1 + 0.12 * s.glow[h])
        if s.glow[h] > 0.05 {
            ctx.fill(Path(ellipseIn: CGRect(x: s.x[h] - hr * 2.6, y: s.y[h] - hr * 2.6, width: hr * 5.2, height: hr * 5.2)),
                     with: .radialGradient(Gradient(colors: [hubLight.color(0.28 * s.glow[h]), hubLight.color(0)]), center: pt(h), startRadius: hr * 0.4, endRadius: hr * 2.6))
        }
        if s.cellA > 0.01 { drawCell(h, hr, hubCell, hubNucleus, s.wN(h) * s.cellA) }
        if s.cellA < 0.99 { drawDot(h, s.radius[h], hubLight, s.wN(h) * (1 - s.cellA), s.glow[h] * 0.6) }
        drawLabels(base, size: size)
    }

    mutating func drawCell(_ i: Int, _ rad: Double, _ rgb: RGB, _ nucleus: RGB, _ alpha: Double) {
        guard alpha > 0.003 else { return }
        let s = sim, rm = s.reduceMotion
        let asp = rm ? 1 : 1 + 0.09 * sin(s.t * 0.55 + s.phase[i] * 3), ang = s.phase[i] + (rm ? 0 : s.t * 0.08) + s.rot
        let r = img(tex.cell(rgb))
        var c = ctx; c.opacity = min(1, alpha)
        c.translateBy(x: s.x[i], y: s.y[i]); c.rotate(by: .radians(ang)); c.scaleBy(x: rad * asp / 34, y: rad / asp / 34)
        c.draw(r, in: CGRect(x: -36, y: -36, width: 72, height: 72))
        let nx = s.nucX[i], ny = s.nucY[i]
        c.fill(Path(ellipseIn: CGRect(x: nx - 12, y: ny - 12, width: 24, height: 24)),
               with: .radialGradient(Gradient(stops: [.init(color: nucleus.color(0.45), location: 0), .init(color: nucleus.color(0.62), location: 0.8), .init(color: nucleus.color(0), location: 1)]),
                                     center: CGPoint(x: nx - 3, y: ny - 3), startRadius: 0, endRadius: 12))
        c.fill(Path(ellipseIn: CGRect(x: nx + 2.5 - 3.2, y: ny + 1.5 - 3.2, width: 6.4, height: 6.4)), with: .color(nucleus.color(0.75)))
    }

    mutating func drawDot(_ i: Int, _ radius: Double, _ rgb: RGB, _ alpha: Double, _ glow: Double) {
        guard alpha > 0.003 else { return }
        let rad = radius * pow(sim.Z, -0.45)
        sprite(tex.bloom(rgb), sim.x[i], sim.y[i], rad * 3.4, alpha * 0.14)
        // an active note deepens in tone, like ink soaking into paper
        var c = ctx; c.opacity = min(1, alpha)
        c.fill(Path(ellipseIn: CGRect(x: sim.x[i] - rad, y: sim.y[i] - rad, width: rad * 2, height: rad * 2)), with: .color(rgb.scaled(1 - 0.32 * glow).color()))
    }
}

// MARK: - Graph canvas with touch handling

/// UIKit touch view, so pinch, drag and tap follow exactly the same rules as the Page.
struct TouchLayer: UIViewRepresentable {
    let sim: WikiGraphSim
    /// True only while this graph page is the one on screen; a pushed note
    /// must keep its system edge-back gesture.
    let blocksBackSwipe: Bool

    func makeUIView(context: Context) -> TouchView {
        let v = TouchView()
        v.sim = sim
        v.blocksBackSwipe = blocksBackSwipe
        v.isMultipleTouchEnabled = true
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ v: TouchView, context: Context) {
        v.sim = sim
        v.blocksBackSwipe = blocksBackSwipe
    }

    final class TouchView: UIView, SidebarDrawerPanExcluding {
        weak var sim: WikiGraphSim?
        private weak var scroll: UIScrollView?
        private weak var popNavigation: UINavigationController?
        /// iOS 26's full-screen content pop gesture. Disabled only while this
        /// graph page is topmost: the leading-edge recognizer is left alone,
        /// so a swipe from the screen edge still goes back while a pan that
        /// starts anywhere else drives the canvas.
        private weak var contentPopGesture: UIGestureRecognizer?
        private var contentPopWasEnabled: Bool?

        var blocksBackSwipe = false {
            didSet {
                guard blocksBackSwipe != oldValue else { return }
                if blocksBackSwipe { installPopGuard() } else { releasePopGuard() }
            }
        }

        private func enclosingScroll() -> UIScrollView? { var v = superview; while let s = v { if let sc = s as? UIScrollView { return sc }; v = s.superview }; return nil }

        /// iOS 26 added `interactiveContentPopGestureRecognizer`: a horizontal
        /// pan anywhere in the content area pops the page (device 2026-11-30:
        /// a mid-graph pan went back). Disable only that recognizer while the
        /// graph is on top; `interactivePopGestureRecognizer` keeps its
        /// leading-edge pop, and the flag is released when a pushed note
        /// covers this view or the page disappears.
        private func installPopGuard() {
            guard window != nil else { return }
            if popNavigation == nil { popNavigation = enclosingNavigation() }
            guard let navigation = popNavigation else { return }
            if contentPopGesture == nil {
                guard let gesture = navigation.interactiveContentPopGestureRecognizer
                else { return }
                contentPopGesture = gesture
                contentPopWasEnabled = gesture.isEnabled
            }
            contentPopGesture?.isEnabled = false
        }

        private func releasePopGuard() {
            if let gesture = contentPopGesture, let was = contentPopWasEnabled {
                gesture.isEnabled = was
            }
            contentPopGesture = nil
            contentPopWasEnabled = nil
            popNavigation = nil
        }

        private func enclosingNavigation() -> UINavigationController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let nav = current as? UINavigationController { return nav }
                if let vc = current as? UIViewController,
                   let nav = vc.navigationController { return nav }
                responder = current.next
            }
            guard let root = window?.rootViewController else { return nil }
            return Self.navigation(in: root, depth: 0)
        }

        private static func navigation(
            in controller: UIViewController,
            depth: Int
        ) -> UINavigationController? {
            guard depth < 6 else { return nil }
            if let nav = controller as? UINavigationController { return nav }
            if let nav = controller.navigationController { return nav }
            if let presented = controller.presentedViewController,
               let nav = navigation(in: presented, depth: depth + 1) { return nav }
            for child in controller.children {
                if let nav = navigation(in: child, depth: depth + 1) { return nav }
            }
            return nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                releasePopGuard()
            } else if blocksBackSwipe {
                installPopGuard()
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            // A navigation layout pass may have re-enabled the content pop;
            // re-assert it before this touch can be mistaken for a back swipe.
            if blocksBackSwipe { installPopGuard() }
            if scroll == nil { scroll = enclosingScroll() }
            scroll?.isScrollEnabled = false   // the graph owns this gesture
            for t in touches { sim?.touchDown(ObjectIdentifier(t), t.location(in: self)) }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { for t in touches { sim?.touchMove(ObjectIdentifier(t), t.location(in: self)) } }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finish(touches) }
        private func finish(_ touches: Set<UITouch>) {
            for t in touches { sim?.touchUp(ObjectIdentifier(t)) }
            if sim?.pointers.isEmpty ?? true { scroll?.isScrollEnabled = true }
        }
    }
}

/// 低频帧率探针：5 秒窗口里只要出现 ≥50 ms 的帧间隔就写一条
/// `wiki.graph.frame`，没有掉帧就什么都不写。用来真机对照
/// 「后台流式中 vs 空闲」两组，判断图谱是否被主线程工作拖慢。
final class WikiGraphFrameProbe {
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

struct WikiGraphCanvas: View {
    @ObservedObject var sim: WikiGraphSim
    let isActive: Bool
    let onOpen: (Int) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frameProbe = WikiGraphFrameProbe()

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isActive)) { tl in
                let _ = sim.prepare(size: geo.size, dark: scheme == .dark, now: tl.date)
                let _ = updateLabelRect()
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        if isActive {
                            frameProbe.record(tl.date, nodes: sim.noteCount, zoom: sim.Z)
                        }
                        var p = Painter(sim: sim, ctx: ctx)
                        if sim.dark { p.drawCosmos(size: size) } else { p.drawLight(size: size) }
                    }
                    TouchLayer(sim: sim, blocksBackSwipe: isActive)
                    // 标签的点击由触摸层的 labelRect 命中处理（UIKit 层在上）。
                    if let sel = sim.selected, sim.Z >= 0.35, sim.labelAlpha > 0.02 {
                        selectedLabel(sel)
                            .opacity(sim.labelAlpha)
                            .offset(
                                x: sim.originX + sim.x[sel] * sim.Z + 10,
                                y: sim.originY + sim.y[sel] * sim.Z + 12
                            )
                    }
                }
            }
        }
        .onAppear {
            sim.reduceMotion = reduceMotion
            sim.onOpen = onOpen
        }
        .onDisappear { sim.onOpen = nil }
        .onChange(of: reduceMotion) { _, v in sim.reduceMotion = v }
        .accessibilityElement()
        .accessibilityLabel("关系图谱，\(sim.noteCount) 篇笔记")
        .accessibilityValue(
            sim.selected.map { "已选中 \(sim.displayName($0))，链接 \(sim.selectedLinks) 篇" }
                ?? "未选中笔记"
        )
        .accessibilityAction(named: Text("打开笔记")) {
            if let sel = sim.selected { onOpen(sel) }
        }
        .accessibilityAddTraits(.allowsDirectInteraction)
    }

    /// 选中节点的标签：纸卡 + 1 物理像素发丝线，贴节点走。
    private func selectedLabel(_ i: Int) -> some View {
        Text(sim.displayName(i))
            .font(WikiStyle.font(11, weight: .medium))
            .foregroundStyle(WikiStyle.ink(scheme))
            .lineLimit(1)
            .truncationMode(.middle)
            // Explicit width: a lone maxWidth in the ZStack eats all 240pt,
            // which stretched a five-letter title across the screen.
            .frame(width: sim.labelCardTextWidth, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WikiStyle.card(scheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        scheme == .dark
                            ? Color.white.opacity(0.16)
                            : WikiStyle.cardBorder(scheme),
                        lineWidth: 1 / UIScreen.main.scale
                    )
            )
            .shadow(
                color: .black.opacity(scheme == .dark ? 0.35 : 0.07),
                radius: 5,
                x: 0,
                y: 2
            )
            .allowsHitTesting(false)
    }

    /// Keep the touch layer's tap target in sync with the drawn card.
    private func updateLabelRect() {
        guard let sel = sim.selected, sim.Z >= 0.35, sim.labelAlpha > 0.02 else {
            sim.labelRect = nil
            sim.labelCardTextWidth = 0
            return
        }
        let text = sim.displayName(sel) as NSString
        let base = UIFont(name: "AnthropicSansMobileVariable-TextRegular", size: 11)
            ?? UIFont.systemFont(ofSize: 11, weight: .medium)
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: base)
        // 4pt of slack: SwiftUI renders the medium weight a hair wider than
        // this regular-weight measurement, and an exact frame would truncate
        // a short title that should have fit.
        let width = min(text.size(withAttributes: [.font: font]).width + 4, 240)
        sim.labelCardTextWidth = width
        sim.labelRect = CGRect(
            x: CGFloat(sim.originX + sim.x[sel] * sim.Z + 6),
            y: CGFloat(sim.originY + sim.y[sel] * sim.Z + 8),
            width: width + 26,
            height: font.lineHeight + 16
        )
    }
}

extension WikiGraphSim {
    /// Called once per frame before drawing.
    func prepare(size: CGSize, dark: Bool, now: Date) {
        self.size = size; self.dark = dark
        advance(to: now)
    }
}

