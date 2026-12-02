import Combine
import CoreMotion
import SwiftUI
import UIKit

// Wiki relationship graph — visual layer, ported from the final
// "Wiki 关系图谱 动态预览" Page (graph-cosmos.html) and adapted to AA:
// optional selection, infinite canvas (0.12–8× zoom around the graph
// centre, unbounded pan at any zoom), two-finger twist (art1), and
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
//
// v2 (2026-11-30, real vault):
// - Layout: see v3 below (original composition, crowded islands grown, relaxed so no two notes overlap).
// - Collision: notes that touch (a drag, a ripple) push apart gently.
// - Labels: map-style. Type shrinks as you zoom out and grows as you zoom in, labels never overlap each other or
//   the bigger notes, try four spots, fade instead of popping, and stay put while you pan (hysteresis).
//   Drawn from cached bitmaps, so 360+ labels no longer stall the main thread.
// - Close-up (light): links end at the membranes and stay hairline at any zoom; cells are baked at 256 px and get
//   a crisp vector membrane and nuclear envelope up close; cells grow slower than the layout when zooming.
// - Signals: release → conduct → activate. A tapped note releases to every linked note, nearest first; each one
//   activates (fluorescence with a soft attack, a damped swell) and stays refractory for a moment, so the wave
//   spreads outward instead of echoing. Linked notes stay faintly lit while a note is selected.
// - Performance: faint stars, motes and light-mode dust are batched into a few paths instead of thousands of sprites.
// v3 (2026-11-30 20:21): the user's original composition kept (13 islands over the 166 disc), crowded islands grown
//   just enough to stop overlaps; motion in four layers: tide → island wake → signals → avalanche.
//   Each island has its own temperament: breathing rate/depth by size, a slow wander, its wash turning its own way.
// art1 (2026-12-01): watercolour + touch.
// - Washes (light, cells on): baked per topic with a wet edge, pigment separation, sparse backruns, faint granulation
//   (inside washes only; blank paper stays clean). A waking island's wash bleeds out a little (wet-in-wet).
// - Gestures (one TouchLayer, raw touches; pinch and twist read the same two touches, so they always coexist):
//     1 finger on a note        → pending; moves 6pt = drag the note, lifts < 0.4 s = tap (select + release)
//     1 finger on empty space   → Z > 1.3: pan (as before); Z ≤ 1.3 (overview): stir (cells nudged, wash dragged,
//                                 relaxes ~1.5 s); Reduce Motion: always pan
//     tap / double-tap empty    → release selection + ripple / zoom to fit (unchanged)
//     2 fingers                 → pinch zoom about the midpoint; twisting > ~5° also turns the disc (rigidly, cells and
//                                 velocities together). Overview: turns about the disc centre; zoomed in: about the
//                                 fingers. Release while turning → coasts, decays over ~2–3 s (none under Reduce Motion).
//                                 A second finger still cancels a drag. A new touch catches a coasting disc.
// - Washes trail the cells' rotation (viscous lag ≤ ~4.6°) and smear faintly along a fast hand spin; a soft haptic tick
//   (UIImpactFeedbackGenerator .soft, 0.35, ≥ 0.12 s apart) when an island passes the top during a hand turn.
// - Tilt parallax (light only, CoreMotion 30 Hz, low-passed): dust ring 5pt, washes 3pt, links 1.2pt, cells
//   0.3–2.1pt by depth, labels 0.5pt at full tilt.
// - Reduce Motion: no coast, no tilt, no stir displacement, no wet-in-wet. Dark mode visuals unchanged.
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

    // MARK: watercolour washes (art1)

    /// 纯色相旋转与饱和度提纯（不掺灰、不泛白）。
    static func hueShift(_ c: RGB, _ deg: Double, satBoost: Double = 1.0, lumShift: Double = 0.0) -> RGB {
        let r = c.r / 255, g = c.g / 255, b = c.b / 255, mx = max(r, g, b), mn = min(r, g, b)
        var l = (mx + mn) / 2, d = mx - mn
        var h = 0.0, s = 0.0
        if d > 0 {
            s = d / (1 - abs(2 * l - 1))
            if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
            h *= 60
        }
        h = ((h + deg).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        s = min(1, max(0, s * satBoost))
        l = min(0.92, max(0.18, l + lumShift))
        let C = (1 - abs(2 * l - 1)) * s, X = C * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1)), m = l - C / 2
        let o: (Double, Double, Double) = h < 60 ? (C, X, 0) : h < 120 ? (X, C, 0) : h < 180 ? (0, C, X) : h < 240 ? (0, X, C) : h < 300 ? (X, 0, C) : (C, 0, X)
        return RGB(((o.0 + m) * 255).rounded(), ((o.1 + m) * 255).rounded(), ((o.2 + m) * 255).rounded())
    }

    static func hueShift(_ c: RGB, _ deg: Double) -> RGB {
        let r = c.r / 255, g = c.g / 255, b = c.b / 255, mx = max(r, g, b), mn = min(r, g, b), l = (mx + mn) / 2, d = mx - mn
        var h = 0.0, s = 0.0
        if d > 0 {
            s = d / (1 - abs(2 * l - 1))
            if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
            h *= 60
        }
        h = ((h + deg).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let C = (1 - abs(2 * l - 1)) * s, X = C * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1)), m = l - C / 2
        let o: (Double, Double, Double) = h < 60 ? (C, X, 0) : h < 120 ? (X, C, 0) : h < 180 ? (0, C, X) : h < 240 ? (0, X, C) : h < 300 ? (X, 0, C) : (C, 0, X)
        return RGB(((o.0 + m) * 255).rounded(), ((o.1 + m) * 255).rounded(), ((o.2 + m) * 255).rounded())
    }

    /// Integer hash in [0, 1), the Page's `hash2` (sparse granules are placed by it).
    static func hash2(_ i: Int, _ j: Int, _ s: Int) -> Double {
        let v = Int64(i) &* 374_761_393 &+ Int64(j) &* 668_265_263 &+ Int64(s) &* 1_442_695_041
        var h = UInt32(truncatingIfNeeded: v)
        h = (h ^ (h >> 13)) &* 1_274_126_177
        h ^= h >> 16
        return Double(h) / 4_294_967_296
    }

    /// Straight RGBA bytes → premultiplied CGImage.
    static func rgbaImage(_ data: [UInt8], _ size: Int) -> CGImage {
        var d = data
        for k in stride(from: 0, to: d.count, by: 4) {
            let a = Int(d[k + 3])
            d[k] = UInt8(Int(d[k]) * a / 255); d[k + 1] = UInt8(Int(d[k + 1]) * a / 255); d[k + 2] = UInt8(Int(d[k + 2]) * a / 255)
        }
        let provider = CGDataProvider(data: Data(d) as CFData)!
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    struct Wash { let wash: CGImage; let bleed: CGImage }

    /// A topic's watercolour wash, baked once. The same fbm cloud as `nebula` (so the even per-topic wash keeps its
    /// character), plus: a wet edge (pigment dried at a wobbly water line: a slightly deeper band whose width and
    /// strength wander; holes inside the wash stay unrimmed), pigment separation (the rim leans 18° toward a
    /// neighbouring hue), 0–2 backruns (paler bloom, soft darker cauliflower fringe), a faint paper-tooth settling and
    /// a few sparse granules inside the wash only. `bleed` is a feathery band just outside the water line that comes
    /// up while an island is awake (wet-in-wet). 256 px.
    static func wash(_ c: RGB, seed: Double, size sz: Int = 256) -> Wash {
        let nz = Noise(seed), nz2 = Noise(seed + 7), nzE = Noise(seed + 101), nzB = Noise(seed + 131), nzG = Noise(seed + 151)
        let alt = hueShift(c, -14, satBoost: 1.18), pure = hueShift(c, 0, satBoost: 1.15, lumShift: 0.03), rimCol = hueShift(c, -10, satBoost: 1.25, lumShift: -0.06), S = Double(sz), N = sz * sz
        var A = [Double](repeating: 0, count: N), Q = A
        for j in 0..<sz { for i in 0..<sz {
            let u = Double(i) / S * 2 - 1, v = Double(j) / S * 2 - 1, rr = hypot(u, v)
            var f = 0.0, amp = 0.55, fr = 3.2
            for _ in 0..<5 { f += nz(u * fr + 11, v * fr + 5) * amp; amp *= 0.5; fr *= 2.03 }
            var w = 0.0; amp = 0.5; fr = 4
            for _ in 0..<4 { w += (1 - abs(nz2(u * fr + 3, v * fr + 9) * 2 - 1)) * amp; amp *= 0.5; fr *= 2.1 }
            let fall = pow(max(0, 1 - rr * rr), 1.45), p = j * sz + i
            let core = pow(max(0, 1 - rr / 0.82), 1.35) * 0.58
            let cloud = pow(max(0, f - 0.28) * 1.75, 1.35) * fall
            Q[p] = (core + max(0, f - 0.28) * 1.5 * fall) * 0.85
            A[p] = core + cloud * 0.72 + pow(w * 0.62, 3) * fall * 0.38
        } }
        // backruns: 0–2 per wash, only where the wash is well inside (above the 60th percentile of its density)
        var qs: [Double] = []
        for p in stride(from: 0, to: N, by: 7) where Q[p] > 0 { qs.append(Q[p]) }
        qs.sort()
        let qT = qs.isEmpty ? 1 : qs[Int(Double(qs.count) * 0.6)]
        var R = PM(seed * 7919 + 3); for _ in 0..<5 { _ = R.next() }
        let nb = R.next() < 0.4 ? 0 : 1
        var blooms: [(x: Double, y: Double, r: Double, ph: Double)] = []
        var tries = 0
        while blooms.count < nb && tries < 200 {
            tries += 1
            let i = Int(S * (0.2 + R.next() * 0.6)), j = Int(S * (0.2 + R.next() * 0.6))
            if Q[j * sz + i] < qT { continue }
            if blooms.contains(where: { hypot($0.x - Double(i), $0.y - Double(j)) < S * 0.22 }) { continue }
            let br = S * (0.06 + R.next() * 0.05), ph = R.next() * 50
            blooms.append((x: Double(i), y: Double(j), r: br, ph: ph))
        }
        var wd = [UInt8](repeating: 0, count: N * 4), bd = wd
        for j in 0..<sz { for i in 0..<sz {
            let p = j * sz + i, u = Double(i) / S * 2 - 1, v = Double(j) / S * 2 - 1, rr = hypot(u, v)
            var a = A[p]
            // 自然散逸边界：用 2D 噪声打破圆弧轮廓，羽化过渡，杜绝“花瓣”状外圈
            let e1 = nzE(u * 2.3 + 4, v * 2.3 + 1), e2 = nzE(u * 5.7 + 9, v * 5.7 + 3), e3 = nzE(u * 3.9 + 17, v * 3.9 + 5), e4 = nzE(u * 1.2 + 31, v * 1.2 + 13)
            let R0 = 0.78 + 0.22 * (e1 - 0.5) * 2 + 0.14 * (e4 - 0.5) * 2, wl = rr / R0, rw = 0.12 + 0.14 * e2
            let out = 1 - 0.92 * smooth((wl - 0.82) / (0.28 + 0.26 * e3))
            let rx = (1 - wl) * R0 / rw - 0.45
            let rim = exp(-(rx * rx) * 1.8) * (wl < 1.15 ? 1 : 0)
            // 仅在局部浓处留极淡断续水痕，不连成圆形花瓣边
            let rimA = rim * 0.09 * smooth((e2 * 0.55 + e3 * 0.45 - 0.48) / 0.35) * smooth(a / 0.04)
            a *= out
            let q = Q[p] * out
            // 饱满清透水彩：高纯度色浆＋柔和中心透光＋纯净湿边色相沉淀
            let sep = 0.55 * smooth((wl - 0.52) / 0.42)
            var r = pure.r + (alt.r - pure.r) * sep, g = pure.g + (alt.g - pure.g) * sep, bl = pure.b + (alt.b - pure.b) * sep
            let hot = min(1, a * 1.2)
            r += (255 - r) * hot * 0.18; g += (255 - g) * hot * 0.16; bl += (255 - bl) * hot * 0.14
            let dk = min(1, rim * 0.72)
            r += (rimCol.r - r) * dk * 0.58; g += (rimCol.g - g) * dk * 0.58; bl += (rimCol.b - bl) * dk * 0.58
            a += rimA
            // 极轻柔的水痕回流，无脏斑
            for o in blooms {
                let dx = Double(i) - o.x, dy = Double(j) - o.y, d = hypot(dx, dy)
                if d > o.r * 1.7 { continue }
                let t2 = atan2(dy, dx), ca = cos(t2), sa = sin(t2)
                let rad = o.r * (1 + 0.28 * (nzB(o.ph + ca * 1.4, o.ph + sa * 1.4) - 0.5) * 2 + 0.12 * (nzB(o.ph + 20 + ca * 4.2, o.ph + sa * 4.2) - 0.5) * 2)
                let dd = d / rad, inside = smooth(min(1, Q[p] / (qT * 0.7)))
                let pale = (1 - smooth((dd - 0.5) / 0.5)) * 0.32, fz = (dd - 0.97) / 0.18, frg = exp(-(fz * fz)) * 0.22
                a = a * (1 - pale * inside) + frg * inside * max(0.06, a) * 0.7
            }
            // 仅保留极轻微纸纹呼吸，去掉会显脏的深色噪点颗粒
            let inn = smooth((q - 0.04) / 0.1)
            a *= 1 + 0.03 * inn * (nzG(u * 10 + 3, v * 10 + 8) - 0.5) * 2
            let k = p * 4
            wd[k] = UInt8(max(0, min(255, r))); wd[k + 1] = UInt8(max(0, min(255, g))); wd[k + 2] = UInt8(max(0, min(255, bl)))
            wd[k + 3] = UInt8(max(0, min(255, a * 255 * 0.85)))
            // bleed
            let bz = (wl - 1) * R0, bw = 0.05 + 0.07 * nzE(u * 5 + 2, v * 5 + 5), bq = (bz - 0.01) / bw
            let bA = exp(-(bq * bq)) * smooth((nzE(u * 11 + 1, v * 11 + 7) - 0.2) / 0.55) * smooth((bz + 0.12) / 0.08)
            bd[k] = UInt8(max(0, min(255, alt.r))); bd[k + 1] = UInt8(max(0, min(255, alt.g))); bd[k + 2] = UInt8(max(0, min(255, alt.b)))
            bd[k + 3] = UInt8(max(0, min(255, bA * 255 * 0.3)))
        } }
        return Wash(wash: rgbaImage(wd, sz), bleed: rgbaImage(bd, sz))
    }

    /// A brightfield cell: translucent body, refractive membrane, granules, a light crescent and a bright edge.
    /// Baked at 256 px (drawn in the original 72-unit geometry) so a cell stays sharp when zoomed in.
    static func cell(_ rgb: RGB, variant: Int = 0) -> CGImage {
        _ = variant  // 12-01: 细胞外观退回 v4b（去掉液泡/焦散/折射环），保留参数以免改调用处
        let c = context(256, 256), R0: CGFloat = 34, ctr = CGPoint(x: 36, y: 36)
        c.scaleBy(x: 256 / 72, y: 256 / 72)
        c.saveGState()
        c.addEllipse(in: CGRect(x: 2, y: 2, width: 68, height: 68)); c.clip()
        radial(c, [(0, rgb, 0.13), (0.62, rgb, 0.2), (0.84, rgb, 0.42), (0.93, rgb, 0.7), (1, rgb, 0)], c0: ctr, r0: 0, c1: ctr, r1: R0)
        c.restoreGState()
        var q = PM(Double(rgb.key.count * 131))
        for _ in 0..<34 {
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
        c.setLineCap(.round)
        let rr = R0 * 0.86
        for k in 0...24 {   // the bright edge arc on the upper left (from 189° to 297°)
            let a = CGFloat.pi * (1.05 + 0.6 * CGFloat(k) / 24), p = CGPoint(x: 36 + cos(a) * rr, y: 36 + sin(a) * rr)
            k == 0 ? c.move(to: p) : c.addLine(to: p)
        }
        c.strokePath()
        return c.makeImage()!
    }

    /// 冷压水彩纸肌理（256px 无缝平铺），赋予浅色模式真实纸面触感。
    static func paperGrain(size: Int = 256) -> CGImage {
        let nz = Noise(91), nz2 = Noise(137), s = Double(size)
        return image(size) { i, j in
            let u = Double(i) / s * 8, v = Double(j) / s * 8
            let n1 = nz(u, v), n2 = nz2(u * 3.1 + 4, v * 3.1 + 9)
            let tooth = (n1 * 0.65 + n2 * 0.35)
            let dark = max(0, 0.52 - tooth) * 2.1
            return (110, 102, 92, min(255, dark * 28))
        }
    }

    /// 预烘焙细胞核（双层核膜 + 核仁 + 微高光），替代 drawCell 内逐帧新建 Path 与 radialGradient。
    static func nucleus(_ rgb: RGB) -> CGImage {
        let c = context(64, 64)
        c.scaleBy(x: 64.0 / 24.0, y: 64.0 / 24.0)
        radial(c, [(0, rgb, 0.56), (0.8, rgb, 0.74), (1, rgb, 0)],
               c0: CGPoint(x: 9, y: 9), r0: 0, c1: CGPoint(x: 12, y: 12), r1: 12)
        let (cr, cg, cb) = rgb.cg
        c.setFillColor(red: cr, green: cg, blue: cb, alpha: 0.86)
        c.fillEllipse(in: CGRect(x: 14.5 - 3.2, y: 13.5 - 3.2, width: 6.4, height: 6.4))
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
    static let twist = "aa.wiki.graph.twist"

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
    /// Activation: `excite` is the drive (fast decay), `glow` follows it with a soft attack; `refr` is the
    /// refractory timer; `swell` is a damped spring the cell rides when it activates.
    var excite: [Double] = [], refr: [Double] = [], swell: [Double] = [], swellV: [Double] = []
    // labels (screen space, with hysteresis)
    var labelVis: [Double] = [], labelShown: [Bool] = [], labelSlot: [Int] = []
    var lastLabelTime = 0.0
    /// Outer edge of the layout (world units) and the dust ring just outside it.
    var extent = 166.0, ringR = WikiGraphSim.ringRadius
    /// Set by `load`: the first frame with a real size zooms to fit.
    private var needsFit = false
    /// Zoom that fits the whole graph on screen (never above 1).
    var zFit: Double {
        let half = min(Double(size.width), Double(size.height)) / 2 - 22
        return min(1, max(0.12, half / max(1, extent)))
    }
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
    /// 双指旋转开关，默认关。关闭时双指只缩放；关掉的瞬间停下正在滑行的旋转。
    @Published var twistOn = false {
        didSet {
            WikiGraphSettings.store(WikiGraphSettings.twist, twistOn)
            if !twistOn { fling = 0; twistPivot = nil }
        }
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
    /// 「全部标签」：不论缩放都画每个节点的标签，取消数量上限和只画核心
    /// 节点的限制，但仍不允许标签重叠；字号太小（<5.6pt）时淡出，屏幕外的
    /// 节点不画。默认开。
    @Published var allLabels = true {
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
    var reduceMotion = false { didSet { if reduceMotion { skipWelcome(); spin = 0; rot = 0; fling = 0; twistPivot = nil; tiltX = 0; tiltY = 0 } } }
    // art1: washes follow the cells' rotation with a viscous lag (rotW); `fling` is the coast a twist leaves (rigid,
    // decays over ~2–3 s); per-island wet-in-wet spread and stir displacement springs; pigment drags; tilt parallax.
    var rotW = -0.55, cellRot = -0.55, fling = 0.0
    var twistPivot: CGPoint?
    var wet: [Double] = [], washOX: [Double] = [], washOY: [Double] = [], washVX: [Double] = [], washVY: [Double] = []
    struct Streak { var x, y, dx, dy, v: Double; var k: Int; var s: Double; var age = 0.0 }
    var streaks: [Streak] = []
    /// Smoothed tilt in [-1, 1]; targets are written by `WikiGraphMotion`.
    var tiltX = 0.0, tiltY = 0.0, tiltTargetX = 0.0, tiltTargetY = 0.0
    private var islAng: [Double] = [], tickLast = -1.0
    private var tickHapticStorage: UIImpactFeedbackGenerator?
    @MainActor private var tickHaptic: UIImpactFeedbackGenerator {
        if let g = tickHapticStorage { return g }
        let g = UIImpactFeedbackGenerator(style: .soft)
        tickHapticStorage = g
        return g
    }
    private func prepareTickHaptic() {
        MainActor.assumeIsolated { tickHaptic.prepare() }
    }
    private func fireTickHaptic(intensity: CGFloat) {
        MainActor.assumeIsolated {
            tickHaptic.impactOccurred(intensity: intensity)
            tickHaptic.prepare()
        }
    }
    private var lastTime: Date?

    // focus
    var focus = 0.0, focusTarget = 0.0
    var level: [UInt8] = []
    private let tierWeight: [Double] = [1, 1, 0.6, 0.2]
    // switches crossfade
    var nebA = 1.0, cellA = 1.0
    var washReadyAlpha = 0.0, cosmosReadyAlpha = 0.0
    // welcome
    var ti = 0.0, IE = 0.0, IB = 0.0
    var app: [Double] = [], arrival: [Double] = [], arrived: [Bool] = []
    var tagOpacity = 0.0
    // cached selected label width
    var cachedSelIndex: Int?
    var cachedSelTitle: String = ""
    var cachedSelLineH: CGFloat = 0
    // life
    struct Pulse { var e: Int, from: Int, to: Int, p = 0.0, dur: Double, depth: Int, wait: Double, amp: Double, relay: Double, hit = false, fresh = false, aval = false }
    var pulses: [Pulse] = [], queued: [Pulse] = []
    var ripples: [(x: Double, y: Double, age: Double)] = []
    var beat = 0.0, nextBeat = 2.4
    /// While a note is selected it re-releases to its links at an irregular pace.
    var nextRelease = 4.0
    static let maxPulses = 90
    // Motion layers, slowest first:
    // 1. tide: a coherent drift of light across the whole map (like light through tissue or cloud), ~30 s
    // 2. wake: an island's wash deepens for a couple of seconds when a signal crosses into it
    // 3. signals and activation (release → conduct → activate)
    // 4. avalanche: every ~20–40 s one busy note sets off a long cascade along its real links
    var wake: [Double] = [], wakeT: [Double] = []
    var nextAval = 20.0
    /// Each island's temperament: big islands breathe slower and deeper, small ones quicker and lighter; each
    /// wanders on its own slow path and its wash turns its own way.
    struct Temperament { var f, a, w1, w2, p1, p2, amp, spin: Double }
    var isl: [Temperament] = []

    func breath(_ k: Int, _ scale: Double = 1) -> Double {
        guard !reduceMotion, isl.indices.contains(k), topicPhase.indices.contains(k) else { return 1 }
        return 1 + isl[k].a * scale * sin(t * isl[k].f + topicPhase[k])
    }
    func drift(_ k: Int) -> (x: Double, y: Double) {
        guard !reduceMotion, isl.indices.contains(k) else { return (0, 0) }
        let m = isl[k]
        return (m.amp * sin(t * m.w1 + m.p1), m.amp * cos(t * m.w2 + m.p2))
    }
    func islandSpin(_ k: Int) -> Double { !reduceMotion && isl.indices.contains(k) ? t * isl[k].spin : 0 }

    /// The slowest layer: brightness drift in [-1, 1] at a layout point.
    func tide(_ px: Double, _ py: Double) -> Double {
        reduceMotion ? 0 : 0.3 * (sin(px * 0.021 + py * 0.013 - t * 0.21) + sin(-px * 0.017 + py * 0.024 - t * 0.16 + 1.7))
            + 0.4 * sin(px * 0.008 - py * 0.011 + t * 0.09 + 0.4)
    }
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
        allLabels = WikiGraphSettings.stored(WikiGraphSettings.allLabels, default: true)
        let nebulaPreference = WikiGraphSettings.stored(WikiGraphSettings.nebula, default: true)
        nebulaOn = nebulaPreference
        // Stored off: still greet the visit with the intro nebula, then fade.
        // Stored on (or never touched): it stays for the whole visit.
        autoFadeNebula = !nebulaPreference
        starsOn = WikiGraphSettings.stored(WikiGraphSettings.stars, default: true)
        cellsOn = WikiGraphSettings.stored(WikiGraphSettings.cells, default: true)
        twistOn = WikiGraphSettings.stored(WikiGraphSettings.twist, default: false)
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
                let near = ids.map { j -> (Int, Double) in
                    let ex: Double = rx[j] - rx[i], ey: Double = ry[j] - ry[i]
                    return (j, ex * ex + ey * ey)
                }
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
        allocActivity(n)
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
        rotW = rot; cellRot = rot; fling = 0; twistPivot = nil
        zoomTarget = nil; lastTime = nil; drag = nil
        pointers.removeAll(); pointerOrder.removeAll(); pinch = nil
        pending = nil; pinched = false; lastTap = nil; labelRect = nil
        ti = 0; IE = 0; IB = 0; tagOpacity = 0
        cachedSelIndex = nil; cachedSelTitle = ""; cachedSelLineH = 0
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
            // nothing to show: fall back to the prototype islands (all hidden) so every per-island array agrees
            spots = Self.spotTable.map { (dx: $0.0, dy: $0.1, r: $0.2, topic: $0.3) }
            topicPhase = spots.map { _ in 0 }
            extent = 166; ringR = Self.ringRadius
            buildSpotAmbience()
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
            spot.append(ti)          // v2: one island per topic
            core.append(false)
            radius.append(1)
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
        groups = topicNodes
        hub = graph.hub.flatMap { $0 < n ? $0 : nil } ?? 0

        // Links first (the layout needs them); rest lengths come from the finished layout.
        for edge in graph.edges {
            let a = edge.a, b = edge.b
            guard a < n, b < n, a != b else { continue }
            let sameTopic = topic[a] == topic[b]
            addEdge(a, b, 20, a == hub || b == hub ? 2 : (sameTopic ? 0 : 1), sameTopic ? 0 : (R.next() - 0.5) * 0.5)
        }
        degree = Array(repeating: 0, count: n)
        adjacency = Array(repeating: [], count: n)
        for e in ea.indices {
            degree[ea[e]] += 1; degree[eb[e]] += 1
            adjacency[ea[e]].append(e); adjacency[eb[e]].append(e)
        }
        mass = degree.map { max(1, Double($0) / 4) }

        layoutVault(topicCount: max(1, builtTopics.count))
        for i in 0..<n { x[i] = rx[i]; y[i] = ry[i] }
        for e in ea.indices { rest[e] = max(4, hypot(rx[ea[e]] - rx[eb[e]], ry[ea[e]] - ry[eb[e]])) }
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
        allocActivity(n)
        topicPhase = spots.map { _ in R.next() * 6.28 }
        buildSpotAmbience()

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
        if reduceMotion {
            ti = 0; IE = 0; IB = 0; tagOpacity = 0
            for i in app.indices { app[i] = 1; arrived[i] = true }
        }

        buildDust()
        needsFit = true
    }

    private func allocActivity(_ n: Int) {
        excite = Array(repeating: 0, count: n); refr = excite; swell = excite; swellV = excite
        labelVis = excite; labelShown = Array(repeating: false, count: n); labelSlot = Array(repeating: 0, count: n)
        nextAval = 7 + rnd() * 5   // the first avalanche comes soon after the welcome, then every ~20–40 s
    }

    /// Real-vault layout: the original composition, fixed.
    ///
    /// Topics keep the prototype's 13 islands spread over the 166 disc (gaps, long bridges, dust and washes filling
    /// the disc). Only a crowded island grows (radius ∝ √notes) and pushes its neighbours aside just enough, all
    /// inside the disc. Inside an island the notes start on a sunflower spiral, busiest in the middle, then a short
    /// relaxation draws linked notes together and keeps every note's footprint clear. Deterministic; O(iterations × n)
    /// with a spatial grid.
    private func layoutVault(topicCount T: Int) {
        let n = rx.count, Dc = 8.5, disc = Self.ringRadius, gold = 2.399963229728653
        let table = Self.spotTable
        for i in 0..<n {
            radius[i] = i == hub ? 4.2 : min(2.7, 0.85 + 0.4 * Double(degree[i]).squareRoot() + (core[i] ? 0.2 : 0))
        }
        // the largest look (a light-mode cell) decides the footprint
        let vr: [Double] = (0..<n).map { radius[$0] * ($0 == hub ? 2.1 : 2.25) }
        var counts = Array(repeating: 0, count: T)
        for i in 0..<n { counts[topic[i]] += 1 }
        let hubT = topic[hub]
        var ix = [Double](repeating: 0, count: T), iy = ix
        let IR = counts.map { max(7, 0.6 * Dc * Double($0).squareRoot()) }
        for k in 0..<T {
            let sp = table[k % table.count], ring = k / table.count
            let sa = Double(k) * gold, sr = ring == 0 ? 0 : sp.2 * 0.46
            ix[k] = sp.0 + cos(sa) * sr; iy[k] = sp.1 + sin(sa) * sr
        }
        // 1. islands that grew push their neighbours aside; everything stays inside the disc
        if T > 1 {
            for _ in 0..<400 {
                for a in 0..<(T - 1) {
                    for b in (a + 1)..<T {
                        let dx = ix[b] - ix[a], dy = iy[b] - iy[a], d = max(0.01, hypot(dx, dy)), need = IR[a] + IR[b] + 6
                        guard d < need else { continue }
                        let f = (need - d) / d * 0.5, A = IR[a] * IR[a], B = IR[b] * IR[b]
                        var wa = B / (A + B), wb = A / (A + B)
                        if a == hubT { wa = 0; wb = 1 }
                        if b == hubT { wb = 0; wa = 1 }
                        ix[a] -= dx * f * wa; iy[a] -= dy * f * wa; ix[b] += dx * f * wb; iy[b] += dy * f * wb
                    }
                }
                for k in 0..<T where k != hubT {
                    let d = hypot(ix[k], iy[k]), lim = disc - IR[k] - 4
                    if d > lim, d > 0 { let f = (d - lim) / d; ix[k] -= ix[k] * f; iy[k] -= iy[k] * f }
                }
            }
        }
        // 2. sunflower inside each island
        for k in 0..<T {
            let ids = groups.indices.contains(k) ? groups[k].sorted { a, b in
                if (a == hub) != (b == hub) { return a == hub }
                if core[a] != core[b] { return core[a] }
                if degree[a] != degree[b] { return degree[a] > degree[b] }
                return a < b
            } : []
            for (j, i) in ids.enumerated() {
                let r = IR[k] * 0.9 * ((Double(j) + 0.5) / Double(ids.count)).squareRoot(), a = Double(j) * gold + Double(k) * 1.7
                rx[i] = ix[k] + cos(a) * r; ry[i] = iy[k] + sin(a) * r
            }
        }
        rx[hub] = ix[hubT]; ry[hub] = iy[hubT]
        // 3. relax
        let cell = 24.0
        var grid: [Int: [Int]] = [:]
        func key(_ cx: Int, _ cy: Int) -> Int { cx &* 7919 &+ cy }
        func ci(_ v: Double) -> Int { v.isFinite ? Int(max(-1_000_000, min(1_000_000, floor(v / cell)))) : 0 }
        for it in 0..<220 {
            let cool = 1 - Double(it) / 220
            for e in ea.indices {
                let a = ea[e], b = eb[e]
                guard topic[a] == topic[b] else { continue }
                let dx = rx[b] - rx[a], dy = ry[b] - ry[a], d = max(0.01, hypot(dx, dy))
                let f = (d - Dc * 1.25) / d * 0.1 * cool
                if a != hub { rx[a] += dx * f; ry[a] += dy * f }
                if b != hub { rx[b] -= dx * f; ry[b] -= dy * f }
            }
            grid.removeAll(keepingCapacity: true)
            for i in 0..<n { grid[key(ci(rx[i]), ci(ry[i])), default: []].append(i) }
            for i in 0..<n {
                let cx = ci(rx[i]), cy = ci(ry[i])
                for ox in -1...1 {
                    for oy in -1...1 {
                        guard let list = grid[key(cx + ox, cy + oy)] else { continue }
                        for j in list where j > i {
                            let dx = rx[j] - rx[i], dy = ry[j] - ry[i], d = max(0.01, hypot(dx, dy))
                            let m = max(Dc * 0.95, (vr[i] + vr[j]) * 1.3)
                            guard d < m else { continue }
                            let f = (m - d) / d * 0.5
                            var wi = 0.5, wj = 0.5
                            if i == hub { wi = 0; wj = 1 }
                            if j == hub { wj = 0; wi = 1 }
                            rx[i] -= dx * f * wi; ry[i] -= dy * f * wi; rx[j] += dx * f * wj; ry[j] += dy * f * wj
                        }
                    }
                }
            }
            for i in 0..<n where i != hub {
                let k = topic[i], dx = rx[i] - ix[k], dy = ry[i] - iy[k], d = hypot(dx, dy), lim = IR[k] - vr[i] * 0.6
                if d > lim, d > 0 { let f = (d - lim) / d * 0.5; rx[i] -= dx * f; ry[i] -= dy * f }
            }
        }
        // washes keep the original island sizes (they are what fills the disc), grown where an island grew
        spots = (0..<T).map { k in
            (dx: ix[k], dy: iy[k], r: max(table[k % table.count].2, IR[k]), topic: table[k % table.count].3)
        }
        spotAlpha = Array(repeating: 1, count: T)
        extent = disc
        ringR = disc
    }

    /// Refresh the data without losing where the user was looking.
    ///
    /// `load` rebuilds the spiral from scratch — positions start unrotated
    /// while the restored `rot` is not, so a plain reload made the graph
    /// jump and then glide back (device 2026-11-30, returning from a note).
    /// Keep every surviving note's anchor and live position, keyed by path:
    /// node order can change when notes are added or removed.
    func reload(graph: WikiGraphData) {
        let savedRotW = rotW, savedRot = rot, savedSpin = spin, savedPanX = panX, savedPanY = panY, savedZ = Z
        let savedT = t, pendingFit = needsFit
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
        rot = savedRot; spin = savedSpin; rotW = savedRotW; cellRot = savedRot
        panX = savedPanX; panY = savedPanY; Z = savedZ
        needsFit = pendingFit   // a reload that lands before the first frame must not cancel the fit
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
            rest[e] = max(4, hypot(rx[ea[e]] - rx[eb[e]], ry[ea[e]] - ry[eb[e]]))   // same floor as `load`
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

    /// 浅色微尘散逸层：从盘缘自然延伸至 1.95 倍半径，带景深虚化大小微粒，消除生硬截断。
    private func buildDust() {
        dA = []; dR = []; dSize = []; dAlpha = []; dPh = []; dTopic = []
        var R = PM(41)
        for k in 0..<1350 {
            let a = R.next() * 6.283
            let outer = k >= 900
            let rr = outer
                ? ringR * (0.95 + pow(R.next(), 1.35) * 1.0) + R.gauss() * 8
                : ringR * (0.52 + 0.52 * sqrt(R.next())) + R.gauss() * 6
            let softBokeh = R.next() < 0.26
            let size = softBokeh ? (0.95 + R.next() * 0.85) : (0.35 + R.next() * 0.5)
            let ti = R.next() < 0.68 ? -1 : Int(R.next() * 9)
            let falloff = outer
                ? max(0, 1 - (rr - ringR * 0.9) / (ringR * 1.08))
                : max(0, 1 - max(0, rr - ringR * 0.85) / (ringR * 0.45))
            let baseAl = softBokeh ? (0.07 + R.next() * 0.09) : (0.20 + R.next() * 0.36)
            dA.append(a); dR.append(rr); dSize.append(size)
            dAlpha.append(baseAl * falloff * (outer ? 0.75 : 1.0))
            dPh.append(R.next() * 6.28); dTopic.append(ti)
        }
    }

    private func addEdge(_ a: Int, _ b: Int, _ r: Double, _ k: Int, _ bd: Double) {
        ea.append(a); eb.append(b); rest.append(r); kind.append(k); bend.append(bd)
    }

    /// Per-island ambience (nebula spin, cytoplasm motes). Rebuilt whenever the islands change.
    private func buildSpotAmbience() {
        wake = Array(repeating: 0, count: spots.count); wakeT = wake
        wet = wake; washOX = wake; washOY = wake; washVX = wake; washVY = wake; streaks = []
        islAng = Array(repeating: .nan, count: spots.count)
        var tr = PM(79)
        isl = spots.indices.map { k in
            let c = Double(max(1, topics.indices.contains(k) ? topics[k].count : 1))
            return Temperament(f: 0.42 + 0.9 / (1 + c / 6).squareRoot(), a: 0.022 + 0.02 * min(1, c / 60),
                               w1: 0.05 + tr.next() * 0.05, w2: 0.04 + tr.next() * 0.05, p1: tr.next() * 6.28, p2: tr.next() * 6.28,
                               amp: 1.6 + tr.next() * 1.6, spin: (tr.next() < 0.5 ? -1 : 1) * (0.008 + tr.next() * 0.014))
        }
        var r = PM(77)
        nebRot = spots.map { _ in let rot = r.next() * 6.28, dr = (r.next() - 0.5) * 0.05; _ = r.next(); return (rot, dr) }
        motes.removeAll()
        guard !spots.isEmpty else { return }
        // motes in proportion to island area, so a big topic gets a dense cytoplasm and a tiny one a few specks
        let area = spots.map { $0.r * $0.r }, total = area.reduce(0, +)
        var m = PM(78)
        for _ in 0..<520 {
            var u = m.next() * total, k = 0
            while k < spots.count - 1 { u -= area[k]; if u <= 0 { break }; k += 1 }
            let a = m.next() * 6.28, rr = sqrt(m.next()) * spots[k].r * 1.1
            motes.append(Mote(k: k, ox: cos(a) * rr, oy: sin(a) * rr, ph: m.next() * 6.28, sp: 0.2 + m.next() * 0.5))
        }
    }

    private func buildCosmosData() {
        buildSpotAmbience()
        guard bgStars.isEmpty else { return }   // the sky never changes; build it once
        var r = PM(77)
        for _ in 0..<1400 {
            let a = r.next() * 6.283, rr = sqrt(r.next()) * 330, m = pow(r.next(), 3.2)
            let temp = Int(pow(r.next(), 0.8) * Double(temps.count))
            let layer = r.next() < 0.6 ? 0.25 : (r.next() < 0.7 ? 0.45 : 0.7)
            bgStars.append(BgStar(a: a, rr: rr, m: m, temp: min(6, temp), layer: layer, ph: r.next() * 6.28, sf: 0.3 + r.next() * 1.6))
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
        if selected != i { selected = i; nextRelease = 3.5 + rnd() * 3 }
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
        washReadyAlpha += ((WikiGraphTextures.shared.stains.isEmpty ? 0 : 1) - washReadyAlpha) * min(1, dt * 6)
        cosmosReadyAlpha += ((WikiGraphTextures.shared.nebulae.isEmpty ? 0 : 1) - cosmosReadyAlpha) * min(1, dt * 6)
        for _ in 0..<3 { step(dt / 3) }
        collide()
        life(dt)
        art(dt)
        settle(dt)
    }

    private func welcome(_ dt: Double) {
        guard ti <= 6 else { return }
        ti += dt
        for i in app.indices {
            app[i] = smooth((ti - arrival[i]) / 0.6)
            if !arrived[i] && ti >= arrival[i] { arrived[i] = true; excite[i] = max(excite[i], i == hub ? 0.9 : 0.35 + rnd() * 0.25) }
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
        rot += spin * dt
        if fling != 0 {   // the coast after a twist
            let d = fling * dt
            turn(d)
            if let p = twistPivot, Z > 1.3 { rotatePan(about: p, by: d) }
            fling *= pow(0.42, dt)
            if abs(fling) < 0.004 || reduceMotion { fling = 0; twistPivot = nil }
        }
        spin += (idle - spin) * min(1, dt * 0.8)
        let flow = reduceMotion ? 0.0 : 1.0, c = cos(rot), s = sin(rot)
        for i in rx.indices {
            let k = spot[i], sp = spots[k], br = breath(k), dr = drift(k)
            let lx = sp.dx + (rx[i] - sp.dx) * br + dr.x, ly = sp.dy + (ry[i] - sp.dy) * br + dr.y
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

    // MARK: art1 — watercolour motion, twist, stir, tilt

    /// A hand turn is rigid: rotation, every cell and its velocity turn together (the springs only carry the idle spin),
    /// so the disc stays under the fingers while it is twisted and while it coasts.
    func turn(_ d: Double) {
        guard d != 0, d.isFinite else { return }
        rot += d
        let c = cos(d), s = sin(d)
        for i in x.indices {
            let a = x[i], b = y[i]; x[i] = a * c - b * s; y[i] = a * s + b * c
            let va = vx[i], vb = vy[i]; vx[i] = va * c - vb * s; vy[i] = va * s + vb * c
        }
    }

    /// Zoomed in, a twist (and its coast) turns about the fingers: the screen origin swings around the pivot too.
    private func rotatePan(about p: CGPoint, by d: Double) {
        let w2 = Double(size.width) / 2, h2 = Double(size.height) / 2 + 4
        let ox = w2 + panX - Double(p.x), oy = h2 + panY - Double(p.y), c = cos(d), s = sin(d)
        panX = Double(p.x) + ox * c - oy * s - w2
        panY = Double(p.y) + ox * s + oy * c - h2
    }

    static func wrap(_ a: Double) -> Double {
        var v = (a + .pi).truncatingRemainder(dividingBy: 2 * .pi)
        if v < 0 { v += 2 * .pi }
        return v - .pi
    }

    /// Per frame, after `life`: wash viscosity, wet-in-wet, stir relax, tilt smoothing, haptic ticks.
    private func art(_ dt: Double) {
        guard !rx.isEmpty else { return }
        let rm = reduceMotion
        // where the cells actually are, as a rotation (they ride springs, so they trail `rot` a little)
        var sx = 0.0, sy = 0.0
        let c = cos(rot), sn = sin(rot)
        for i in stride(from: 0, to: rx.count, by: 3) {
            let tx = rx[i] * c - ry[i] * sn, ty = rx[i] * sn + ry[i] * c, r2 = tx * tx + ty * ty
            guard r2 >= 900 else { continue }
            let d = atan2(y[i], x[i]) - atan2(ty, tx), w = r2.squareRoot()
            sx += cos(d) * w; sy += sin(d) * w
        }
        cellRot = rot + ((sx != 0 || sy != 0) ? atan2(sy, sx) : 0)
        // the washes are liquid: they follow the cells with a viscous lag, never more than ~4.6°
        rotW += Self.wrap(cellRot - rotW) * min(1, dt * (rm ? 60 : 3.5))
        let lag = Self.wrap(cellRot - rotW)
        if abs(lag) > 0.08 { rotW = cellRot - (lag > 0 ? 0.08 : -0.08) }
        var dragPullK = -1, dragPullX = 0.0, dragPullY = 0.0
        if !rm, case let .node(di, _, _) = drag, spot.indices.contains(di), rx.indices.contains(di) {
            let k = spot[di]
            let ax = rx[di] * c - ry[di] * sn, ay = rx[di] * sn + ry[di] * c
            let dx = x[di] - ax, dy = y[di] - ay
            let cnt = groups.indices.contains(k) ? max(1, groups[k].count) : 10
            let w = (di == hub || core[di]) ? 0.55 : min(0.65, 0.25 + 1.8 / Double(cnt))
            let len = hypot(dx * w, dy * w), lim = 24.0
            let sc = len > lim ? lim / len : 1.0
            dragPullK = k; dragPullX = dx * w * sc; dragPullY = dy * w * sc
            if wakeT.indices.contains(k) { wakeT[k] = max(wakeT[k], min(0.45, len / 32)) }
        }
        for k in wet.indices {
            // wet-in-wet: a waking island's wash edge creeps out softly, then settles slowly
            let wk = (!rm && wake.indices.contains(k)) ? wake[k] : 0
            wet[k] += (wk - wet[k]) * min(1, dt * (wk > wet[k] ? 0.9 : 0.32))
            // 拖动节点时把对应岛的晕色也温柔带过去；松手后由欠阻尼弹簧平顺回弹
            let tx = (k == dragPullK) ? dragPullX : 0.0
            let ty = (k == dragPullK) ? dragPullY : 0.0
            washVX[k] += (12 * (tx - washOX[k]) - 5.2 * washVX[k]) * dt
            washVY[k] += (12 * (ty - washOY[k]) - 5.2 * washVY[k]) * dt
            washOX[k] += washVX[k] * dt; washOY[k] += washVY[k] * dt
        }
        for k in streaks.indices.reversed() {
            streaks[k].age += dt
            if streaks[k].age > 1.5 { streaks.remove(at: k) }
        }
        let tk = min(1, dt * 4), on = !rm
        tiltX += ((on ? tiltTargetX : 0) - tiltX) * tk; tiltY += ((on ? tiltTargetY : 0) - tiltY) * tk
        // a soft tick when an island passes the top while the disc is turned by hand (never for the idle drift)
        let fast = abs(fling) > 0.25 || (pinch?.twist ?? false)
        for k in spots.indices where islAng.indices.contains(k) {
            guard spotAlpha.indices.contains(k), spotAlpha[k] > 0 else { continue }
            let qx = spots[k].dx, qy = spots[k].dy
            let a = atan2(qx * sin(cellRot) + qy * cos(cellRot), qx * cos(cellRot) - qy * sin(cellRot)), d = Self.wrap(a + .pi / 2)
            if fast, !islAng[k].isNaN, (d < 0) != (islAng[k] < 0), abs(d) < 0.6, hypot(qx, qy) > 20, t - tickLast > 0.12 {
                tickLast = t
                fireTickHaptic(intensity: 0.35)
            }
            islAng[k] = d
        }
    }

    /// One finger on empty space at overview stirs: small cells near the finger are pushed along it, the wash under it
    /// is dragged a little and leaves a soft pigment drag; everything relaxes back over ~1.5 s.
    func stir(_ px: Double, _ py: Double, _ dx: Double, _ dy: Double) {
        guard !reduceMotion, !rx.isEmpty else { return }
        let fx0 = (px - originX) / Z, fy0 = (py - originY) / Z, wx = dx / Z, wy = dy / Z, sp0 = hypot(wx, wy)
        guard sp0 > 0.01 else { return }
        let R = 30.0, cap = min(1, 6 / sp0), ux = wx * cap, uy = wy * cap
        for i in rx.indices where i != hub {
            let ddx = x[i] - fx0, ddy = y[i] - fy0, d2 = ddx * ddx + ddy * ddy
            guard d2 <= R * R else { continue }
            let fo = 1 - d2.squareRoot() / R, f = fo * fo * smooth((2.4 - radius[i]) / 1.3)
            vx[i] += ux * 0.11 * f; vy[i] += uy * 0.11 * f
        }
        let c = cos(rotW), sn = sin(rotW)
        var best = -1.0, bi = 0
        for k in spots.indices where washOX.indices.contains(k) {
            let sp = spots[k], dr = drift(k), qx = sp.dx + dr.x, qy = sp.dy + dr.y
            let cx = qx * c - qy * sn + washOX[k], cy = qx * sn + qy * c + washOY[k]
            let inf = smooth(1 - hypot(cx - fx0, cy - fy0) / (sp.r * 1.5))
            guard inf > 0 else { continue }
            washVX[k] += ux * 0.9 * inf; washVY[k] += uy * 0.9 * inf
            let o = hypot(washOX[k], washOY[k])
            if o > 5 { washOX[k] *= 5 / o; washOY[k] *= 5 / o }
            if inf > best { best = inf; bi = k }
        }
        let far = streaks.last.map { hypot($0.x - fx0, $0.y - fy0) > 4.5 } ?? true
        if best > 0.15, far, streaks.count < 40 {
            streaks.append(Streak(x: fx0, y: fy0, dx: wx / sp0, dy: wy / sp0, v: min(1, sp0 / 8), k: bi, s: best))
        }
    }

    // MARK: collision

    /// A note's footprint in world units at the current zoom (cells shrink in world space as you zoom in).
    func cellRadius(_ i: Int) -> Double {
        let base = i == hub ? radius[i] * 2.1 : radius[i] * 2.25 * (1 + 0.14 * depthZ[i])
        return base * pow(Z, -0.25) * (1 + 0.11 * (swell.indices.contains(i) ? swell[i] : 0))
    }

    private var collideGrid: [Int: [Int]] = [:]

    /// Notes that touch push apart gently. The layout already keeps them clear at rest, so this only works
    /// while a drag or a ripple squeezes them together. Spatial grid, one pass per frame.
    private func collide() {
        let n = x.count
        guard n > 1 else { return }
        let cell = 32.0, zk = pow(Z, -0.25)   // ≥ the largest reach (hub pair at 0.12×: ~29.5), or the 3×3 search misses pairs
        func key(_ cx: Int, _ cy: Int) -> Int { cx &* 7919 &+ cy }
        // clamped: Int(NaN/inf) traps, and one bad frame of physics must not crash the page
        func ci(_ v: Double) -> Int { Int(max(-1e6, min(1e6, (v / cell).rounded(.down)))) }
        for k in collideGrid.keys { collideGrid[k]?.removeAll(keepingCapacity: true) }
        for i in 0..<n { collideGrid[key(ci(x[i]), ci(y[i])), default: []].append(i) }
        for i in 0..<n {
            let cx = ci(x[i]), cy = ci(y[i])
            let ri = radius[i] * (i == hub ? 2.1 : 2.25) * zk
            for ox in -1...1 {
                for oy in -1...1 {
                    guard let list = collideGrid[key(cx + ox, cy + oy)] else { continue }
                    for j in list where j > i {
                        let dx = x[j] - x[i], dy = y[j] - y[i], d2 = dx * dx + dy * dy
                        let m = (ri + radius[j] * (j == hub ? 2.1 : 2.25) * zk) * 1.12 + 1
                        guard d2 < m * m else { continue }
                        let d = max(0.01, d2.squareRoot()), f = (m - d) / d * 0.06
                        vx[i] -= dx * f / mass[i]; vy[i] -= dy * f / mass[i]
                        vx[j] += dx * f / mass[j]; vy[j] += dy * f / mass[j]
                    }
                }
            }
        }
    }

    // MARK: life: release → conduct → activate (no travelling dots)

    /// While a note is selected, its direct links stay faintly lit.
    func primed(_ i: Int) -> Double { selected != nil && level[i] == 1 ? 0.2 * focus : 0 }

    private func send(_ i: Int, to: Int, edge e: Int, depth: Int, delay: Double, amp: Double, relay: Double, aval: Bool = false) {
        guard pulses.count + queued.count < Self.maxPulses else { return }
        let len = max(10, rest[e])
        queued.append(Pulse(e: e, from: i, to: to, dur: (0.55 + len / 55) * (0.85 + rnd() * 0.3) * (aval ? 0.8 : 1), depth: depth,
                            wait: delay, amp: amp, relay: relay, aval: aval))
    }

    /// Layer 4: a busy note lights hard and releases to every link; the cascade relays far more readily than
    /// everyday firing, so it runs through a whole linked region, one note after another.
    private func avalanche() {
        guard !degree.isEmpty else { return }
        var src = pickSource()
        for _ in 0..<12 where degree[src] < 4 { src = pickSource() }
        guard !adjacency[src].isEmpty else { return }
        activate(src, 1); swellV[src] += 1.4
        if wakeT.indices.contains(topic[src]) { wakeT[topic[src]] = max(wakeT[topic[src]], 0.8) }
        var seen = Set<Int>()
        for e in adjacency[src] {
            let o = ea[e] == src ? eb[e] : ea[e]
            guard seen.insert(o).inserted else { continue }
            send(src, to: o, edge: e, depth: 1, delay: 0.08 + rest[e] / 170 + rnd() * 0.12, amp: 0.95, relay: 0.8, aval: true)
        }
    }

    /// One signal along one random link.
    func fire(_ i: Int, depth: Int, delay: Double = 0) {
        let ed = adjacency[i]; guard !ed.isEmpty else { return }
        let e = ed[Int(rnd() * Double(ed.count))], to = ea[e] == i ? eb[e] : ea[e]
        send(i, to: to, edge: e, depth: depth, delay: delay, amp: 0.55 + rnd() * 0.45, relay: 0.42 - Double(depth) * 0.06)
    }

    /// Release to every linked note, nearest first: the delay grows with the link's length, like conduction.
    func release(_ i: Int, amp: Double, relay: Double) {
        var seen = Set<Int>()
        for e in adjacency[i] {
            let o = ea[e] == i ? eb[e] : ea[e]
            guard seen.insert(o).inserted else { continue }
            send(i, to: o, edge: e, depth: 1, delay: 0.06 + rest[e] / 160 + rnd() * 0.1, amp: amp * (0.85 + rnd() * 0.15), relay: relay)
        }
    }

    /// Light a note. A refractory note only flickers and relays nothing, so waves spread outward.
    @discardableResult
    func activate(_ i: Int, _ amp: Double) -> Bool {
        let fresh = refr[i] <= 0, a = fresh ? amp : amp * 0.25
        excite[i] = min(1, max(excite[i], a))
        if fresh { swellV[i] += 2.2 * a; refr[i] = 1.4 + rnd() * 0.9 }
        return fresh
    }

    /// Busier notes fire more often, like hubs in a real network.
    private func pickSource() -> Int {
        let total = degree.reduce(0) { $0 + $1 + 1 }
        var r = rnd() * Double(total)
        for i in degree.indices { r -= Double(degree[i] + 1); if r <= 0 { return i } }
        return degree.count - 1
    }

    /// A tap: the note lights, swells and releases to all its links; about half of them pass it on.
    func tapNode(_ i: Int) {
        select(i)
        guard !reduceMotion else { return }
        activate(i, 1); swellV[i] += 1.2
        release(i, amp: 1, relay: 0.5)
    }

    private func life(_ dt: Double) {
        guard !reduceMotion, !glow.isEmpty else { return }
        let decay = pow(0.22, dt), follow = min(1, dt * 2.2), attack = min(1, dt * 9), drive = pow(0.04, dt)
        let wakeFade = pow(0.45, dt)
        for k in wake.indices {
            wakeT[k] *= wakeFade
            wake[k] += (wakeT[k] - wake[k]) * min(1, dt * (wakeT[k] > wake[k] ? 1.3 : 0.6))
        }
        for i in glow.indices {
            if rnd() < dt * 0.9 { brightTarget[i] = 0.62 + rnd() * 0.55 }
            bright[i] += (brightTarget[i] - bright[i]) * follow
            excite[i] *= drive
            glow[i] *= decay
            if excite[i] > glow[i] { glow[i] += (excite[i] - glow[i]) * attack }   // soft attack, slow fade
            refr[i] -= dt
            swellV[i] += (-60 * swell[i] - 7 * swellV[i]) * dt                       // damped spring: a small overshoot
            swell[i] += swellV[i] * dt
        }
        if ti >= 3.2 {
            if rnd() < dt * 1.6 { let i = Int(rnd() * Double(glow.count)); excite[i] = max(excite[i], 0.45 + rnd() * 0.35) }
            if rnd() < dt * 1.8 { fire(pickSource(), depth: 0) }
            let calm = !dark && cellA < 0.5
            beat += dt
            if !calm && beat > nextBeat {
                beat = 0; nextBeat = 2.1 + rnd() * 1.6; activate(hub, 1)
                for j in 0..<(3 + Int(rnd() * 4)) { fire(hub, depth: 1, delay: Double(j) * 0.06 + rnd() * 0.12) }
            }
            nextAval -= dt
            if nextAval <= 0 { nextAval = 18 + rnd() * 22; avalanche() }
            if let sel = selected {
                nextRelease -= dt
                if nextRelease <= 0 { nextRelease = 3.5 + rnd() * 3; activate(sel, 0.7); release(sel, amp: 0.5, relay: 0) }
            }
        }
        var k = queued.count - 1
        while k >= 0 { queued[k].wait -= dt; if queued[k].wait <= 0 { pulses.append(queued.remove(at: k)) }; k -= 1 }
        k = pulses.count - 1
        while k >= 0 {
            pulses[k].p += dt / pulses[k].dur
            let q = pulses[k]
            if q.p >= 0.62 && !q.hit {
                pulses[k].hit = true; pulses[k].fresh = activate(q.to, 0.75 * q.amp)
                let tk = topic[q.to]
                if wakeT.indices.contains(tk) {   // crossing into an island (or an avalanche) wakes its wash
                    let w = topic[q.from] != tk || q.aval ? (q.aval ? 0.55 : 0.45) * q.amp : 0.12 * q.amp
                    wakeT[tk] = max(wakeT[tk], w)
                }
            }
            if q.p >= 1.45 {   // the link cools a little after the note it fed has lit
                let r = pulses[k]
                if r.fresh && r.depth < (r.aval ? 7 : 4) && rnd() < r.relay {
                    for _ in 0..<(rnd() < (r.aval ? 0.38 : 0.18) ? 2 : 1) {
                        let onward = adjacency[r.to].filter { e in
                            let o = ea[e] == r.to ? eb[e] : ea[e]
                            return o != r.from && refr[o] <= 0
                        }
                        guard !onward.isEmpty else { break }
                        let e = onward[Int(rnd() * Double(onward.count))]
                        send(r.to, to: ea[e] == r.to ? eb[e] : ea[e], edge: e, depth: r.depth + 1,
                             delay: r.aval ? 0.06 + rnd() * 0.25 : 0.12 + rnd() * 0.45,
                             amp: r.amp * (r.aval ? 0.9 : 0.8), relay: r.relay * (r.aval ? 0.9 : 0.7), aval: r.aval)
                    }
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

    enum Drag { case node(i: Int, x: Double, y: Double), pan(px: Double, py: Double), stir(px: Double, py: Double) }
    var drag: Drag?
    var pointers: [ObjectIdentifier: CGPoint] = [:], pointerOrder: [ObjectIdentifier] = []
    /// Two-finger state: pinch (d0, z0, anchor wx/wy) and twist (last angle, accumulated angle, engaged, angular
    /// velocity for the coast, last sample time, midpoint for the coast pivot).
    struct Pinch {
        var d0, z0, wx, wy, last: Double
        var tm: Date
        var mx, my: Double
        var acc = 0.0, twist = false, om = 0.0
    }
    var pinch: Pinch?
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
        fling = 0; twistPivot = nil   // a touch catches a coasting disc
        if ti < 3 { ti = max(ti, 3); welcome(0.0001) }
        if let pr = pinchState() {
            let (a, b) = pr
            let mx = (Double(a.x) + Double(b.x)) / 2, my = (Double(a.y) + Double(b.y)) / 2
            // Remember the world point under the fingers: the pinch keeps it
            // there, so the graph grows around the pinch, not the screen.
            let wx = (mx - Double(size.width) / 2 - panX) / Z
            let wy = (my - Double(size.height) / 2 - panY) / Z
            pinch = Pinch(d0: max(1, hypot(Double(b.x - a.x), Double(b.y - a.y))), z0: Z, wx: wx, wy: wy,
                          last: atan2(Double(b.y - a.y), Double(b.x - a.x)), tm: .now, mx: mx, my: my)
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
            // Infinite canvas: zoomed in (Z > 1.3) one finger on empty space
            // pans; at overview it stirs the washes (art1). Reduce Motion: pan.
            if Z > 1.3 || reduceMotion {
                drag = .pan(px: Double(p.p.x), py: Double(p.p.y))
            } else {
                drag = .stir(px: Double(p.p.x), py: Double(p.p.y))
            }
        }
    }

    func touchMove(_ id: ObjectIdentifier, _ p: CGPoint) {
        guard pointers[id] != nil else { return }
        pointers[id] = p
        if var pc = pinch, let pr = pinchState() {
            let (a, b) = pr
            let mx = (Double(a.x) + Double(b.x)) / 2, my = (Double(a.y) + Double(b.y)) / 2
            // Twist: engages after ~5° so a plain pinch never rotates; then the disc turns 1:1 with the fingers
            // (zoomed in, about them: the anchor turns too, so the point under the fingers stays put).
            let an = atan2(Double(b.y - a.y), Double(b.x - a.x)), da = Self.wrap(an - pc.last), now = Date.now
            let dts = max(0.004, now.timeIntervalSince(pc.tm))
            pc.last = an; pc.tm = now; pc.acc += da; pc.mx = mx; pc.my = my
            if twistOn && !pc.twist && abs(pc.acc) > 0.09 { pc.twist = true; prepareTickHaptic() }
            if pc.twist {
                turn(da)
                if Z > 1.3 { let c = cos(da), s = sin(da), wx = pc.wx; pc.wx = wx * c - pc.wy * s; pc.wy = wx * s + pc.wy * c }
                pc.om = pc.om * 0.55 + (da / dts) * 0.45
            }
            pinch = pc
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
        case .stir(let px, let py):
            stir(Double(p.x), Double(p.y), Double(p.x) - px, Double(p.y) - py); drag = .stir(px: p.x, py: p.y)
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
                tapNode(i)
            } else {
                clearSelection()
                if let lt = lastTap, Date.now.timeIntervalSince(lt) < 0.32 { zoomTarget = zFit; lastTap = nil }
                else {
                    lastTap = .now
                    if !reduceMotion && Z < 1.3 { ripples.append(((pd.p.x - originX) / Z, (pd.p.y - originY) / Z, 0)) }
                }
            }
        }
        pending = nil
        if pointers.count < 2, let pc = pinch {
            // released while still turning → coast (a pause before lifting leaves nothing)
            if pc.twist, !reduceMotion, Date.now.timeIntervalSince(pc.tm) < 0.09 {
                fling = max(-4, min(4, pc.om)); twistPivot = Z > 1.3 ? CGPoint(x: pc.mx, y: pc.my) : nil
            }
            pinch = nil
        }
        if pointers.isEmpty { drag = nil; pinched = false }
    }

    func displayName(_ i: Int) -> String {
        guard name.indices.contains(i) else { return "" }
        if !name[i].isEmpty { return name[i] }
        let tpName = (topic.indices.contains(i) && topics.indices.contains(topic[i])) ? topics[topic[i]].name : ""
        return tpName.isEmpty ? "笔记 \(i)" : "\(tpName) · 笔记 \(i)"
    }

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
    func nodeColor(_ i: Int) -> RGB {
        if i == hub { return dark ? hubDarkStar : hubLight }
        guard topic.indices.contains(i), topics.indices.contains(topic[i]) else { return dark ? dustDark : dustGray }
        return dark ? topics[topic[i]].dark : topics[topic[i]].rgb
    }
}

// MARK: - Texture cache

final class WikiGraphTextures {
    static let shared = WikiGraphTextures()
    private struct CellKey: Hashable { let rgb: RGB; let variant: Int }
    private var core: [RGB: CGImage] = [:], soft: [RGB: CGImage] = [:], cells: [CellKey: CGImage] = [:], nuclei: [RGB: CGImage] = [:]
    private let lock = NSLock()
    private var _stains: [CGImage] = [], _bleeds: [CGImage] = [], _paper: CGImage?
    private var _nebulae: [CGImage] = [], _galaxy: [CGImage] = [], _dust: [CGImage] = []
    private var bakingLight = false, bakingDark = false
    private var memObserver: NSObjectProtocol?

    private init() {
        memObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.releaseUnused(keepingDark: nil)
        }
    }

    var stains: [CGImage] { lock.withLock { _stains } }
    var bleeds: [CGImage] { lock.withLock { _bleeds } }
    var paper: CGImage? { lock.withLock { _paper } }
    var nebulae: [CGImage] { lock.withLock { _nebulae } }
    var galaxy: [CGImage] { lock.withLock { _galaxy } }
    var dust: [CGImage] { lock.withLock { _dust } }

    func ensureLightBaked() {
        lock.lock()
        let ready = !_stains.isEmpty || bakingLight
        if !ready { bakingLight = true }
        lock.unlock()
        guard !ready else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let bakes = WikiGraphSim.spotTable.enumerated().map { k, sp in
                Bake.wash(wikiGraphTopics[sp.3].rgb, seed: Double(k + 31))
            }
            let grain = Bake.paperGrain()
            self.lock.withLock {
                self._stains = bakes.map { $0.wash }
                self._bleeds = bakes.map { $0.bleed }
                self._paper = grain
                self.bakingLight = false
            }
        }
    }

    func ensureDarkBaked() {
        lock.lock()
        let ready = !_nebulae.isEmpty || bakingDark
        if !ready { bakingDark = true }
        lock.unlock()
        guard !ready else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let neb = WikiGraphSim.spotTable.enumerated().map { k, sp in
                Bake.nebula(wikiGraphTopics[sp.3].dark, seed: Double(k + 3))
            }
            let gal = [Bake.nebula(RGB(120, 96, 200), seed: 51, size: 220),
                       Bake.nebula(RGB(70, 120, 190), seed: 52, size: 220),
                       Bake.nebula(RGB(190, 90, 120), seed: 53, size: 220)]
            let dst = [Bake.dustLane(seed: 61), Bake.dustLane(seed: 62)]
            self.lock.withLock {
                self._nebulae = neb; self._galaxy = gal; self._dust = dst
                self.bakingDark = false
            }
        }
    }

    func releaseUnused(keepingDark: Bool?) {
        lock.withLock {
            if keepingDark != false { _stains.removeAll(); _bleeds.removeAll(); _paper = nil; cells.removeAll(); nuclei.removeAll() }
            if keepingDark != true { _nebulae.removeAll(); _galaxy.removeAll(); _dust.removeAll() }
            if keepingDark == nil { core.removeAll(); soft.removeAll() }
        }
    }

    func star(_ c: RGB) -> CGImage { if let i = core[c] { return i }; let i = Bake.sprite(c, soft: false); core[c] = i; return i }
    func bloom(_ c: RGB) -> CGImage { if let i = soft[c] { return i }; let i = Bake.sprite(c, soft: true); soft[c] = i; return i }
    func cell(_ c: RGB, variant: Int = 0) -> CGImage {
        let k = CellKey(rgb: c, variant: variant % 3)
        if let i = cells[k] { return i }
        let i = Bake.cell(c, variant: k.variant)
        cells[k] = i
        return i
    }
    func nucleus(_ c: RGB) -> CGImage { if let i = nuclei[c] { return i }; let i = Bake.nucleus(c); nuclei[c] = i; return i }
}

// MARK: - Label bitmaps

/// Node labels are drawn from small cached bitmaps instead of resolving a SwiftUI `Text` per label per frame.
/// v1 resolved, measured and (in dark mode) shadow-filtered every label every frame; with «全部标签» on a real
/// vault that was 360+ text layouts and offscreen shadow passes per frame, which is what stalled the page.
final class WikiGraphLabelCache {
    static let shared = WikiGraphLabelCache()
    /// Bitmap sizes; a label is drawn from the smallest bucket at or above its size, scaled down a touch.
    static let buckets: [Double] = [6, 7.5, 9, 10.5, 12.5]

    final class Entry {
        let image: CGImage, size: CGSize, pad: CGFloat
        init(image: CGImage, size: CGSize, pad: CGFloat) { self.image = image; self.size = size; self.pad = pad }
    }

    private let cache = NSCache<NSString, Entry>()
    private struct WidthKey: Hashable { let b: Int; let text: String }
    private var widths: [WidthKey: Double] = [:]
    private var shorts: [String: String] = [:]
    private var memObserver: NSObjectProtocol?

    /// Long titles end in an ellipsis after 13 characters. Memoised: labels ask every frame.
    func short(_ name: String) -> String {
        if let v = shorts[name] { return v }
        let v = name.count > 14 ? String(name.prefix(13)) + "…" : name
        shorts[name] = v
        return v
    }

    init() {
        cache.totalCostLimit = 24 << 20
        memObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.cache.removeAllObjects()
            self?.widths.removeAll()
            self?.shorts.removeAll()
        }
    }

    static func bucket(for size: Double) -> Int { buckets.firstIndex { $0 >= size - 0.01 } ?? buckets.count - 1 }

    private func font(_ size: Double) -> UIFont {
        UIFont(name: "AnthropicSansMobileVariable-TextRegular", size: CGFloat(size)) ?? .systemFont(ofSize: CGFloat(size))
    }

    /// Text width in points at the bucket's size. Measured once per label and bucket.
    func width(_ text: String, bucket b: Int) -> Double {
        let key = WidthKey(b: b, text: text)
        if let w = widths[key] { return w }
        let w = Double(ceil((text as NSString).size(withAttributes: [.font: font(Self.buckets[b])]).width))
        widths[key] = w
        return w
    }

    func cached(_ text: String, bucket b: Int, dark: Bool, strong: Bool) -> Entry? {
        cache.object(forKey: "\(b)|\(dark ? 1 : 0)|\(strong ? 1 : 0)|\(text)" as NSString)
    }

    /// Render one label. Plain system-style text; in dark mode a soft dark halo keeps it readable over stars.
    func bake(_ text: String, bucket b: Int, dark: Bool, strong: Bool) -> Entry {
        let f = font(Self.buckets[b])
        let color: UIColor = dark
            ? UIColor(white: 1, alpha: strong ? 0.9 : 0.74)
            : (strong ? UIColor(red: 34 / 255, green: 33 / 255, blue: 31 / 255, alpha: 0.92)
                      : UIColor(red: 64 / 255, green: 62 / 255, blue: 59 / 255, alpha: 0.8))
        var attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
        if dark {
            let sh = NSShadow()
            sh.shadowColor = UIColor.black.withAlphaComponent(0.85); sh.shadowBlurRadius = 3; sh.shadowOffset = .zero
            attrs[.shadow] = sh
        }
        let str = NSAttributedString(string: text, attributes: attrs)
        let pad: CGFloat = dark ? 4 : 1
        let ts = str.size()
        let size = CGSize(width: ceil(ts.width) + pad * 2, height: ceil(ts.height) + pad * 2)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 3; fmt.opaque = false
        let ui = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in str.draw(at: CGPoint(x: pad, y: pad)) }
        let entry = Entry(image: ui.cgImage!, size: size, pad: pad)
        cache.setObject(entry, forKey: "\(b)|\(dark ? 1 : 0)|\(strong ? 1 : 0)|\(text)" as NSString,
                        cost: Int(size.width * size.height * 36))
        return entry
    }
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

    /// Is a note (with a world-space reach `r`) anywhere on screen? Zoomed in, most notes are off screen and
    /// v1 still drew every one of them.
    func onScreen(_ i: Int, _ r: Double) -> Bool {
        let sx = sim.originX + sim.x[i] * sim.Z, sy = sim.originY + sim.y[i] * sim.Z, m = r * sim.Z + 4
        return sx > -m && sx < Double(sim.size.width) + m && sy > -m && sy < Double(sim.size.height) + m
    }

    /// A link that ends at the two membranes instead of running into the middle of a cell.
    func trimmed(_ a: Int, _ b: Int, _ ra: Double, _ rb: Double) -> (CGPoint, CGPoint)? {
        let dx = sim.x[b] - sim.x[a], dy = sim.y[b] - sim.y[a], d = hypot(dx, dy)
        guard d > ra + rb + 0.2 else { return nil }
        let ux = dx / d, uy = dy / d
        return (CGPoint(x: sim.x[a] + ux * ra, y: sim.y[a] + uy * ra), CGPoint(x: sim.x[b] - ux * rb, y: sim.y[b] - uy * rb))
    }

    /// Light-mode world line width: `w` points at 1×, then only a touch heavier as you zoom in
    /// (screen width ∝ Z^0.35: the mesh is ~0.6pt at 3×, ~0.9pt at 8×; v1 grew ×Z, 3.4pt at 8×).
    func lw(_ w: Double) -> Double { w * pow(sim.Z, -0.65) }
    /// Tilt parallax: `pt` screen points of shift at full tilt, in world units (light mode; zero under Reduce Motion).
    func par(_ pt: Double) -> CGPoint { CGPoint(x: sim.tiltX * pt / sim.Z, y: sim.tiltY * pt / sim.Z) }
    /// Light-mode links also darken a little as you zoom in (up to +25% by 4×), so hairlines stay readable.
    var zoomInk: Double { 1 + 0.25 * min(1, max(0, (sim.Z - 1) / 3)) }

    /// Envelope of a signal: rises, peaks as it feeds the next note (p ≈ 0.62), then the link cools.
    static func envelope(_ p: Double) -> Double { smooth(p / 0.45) * (1 - smooth((p - 0.6) / 0.85)) }

    /// 三层体积感神经脉冲连线（外晕 + 色浆/等离子体层 + 亮芯），无移动光点。
    func pulse(_ q: WikiGraphSim.Pulse, _ pc: RGB, width: Double, alpha: Double, ra: Double = 0, rb: Double = 0) {
        let w = min(sim.wN(q.from), sim.wN(q.to))
        let env = Self.envelope(q.p) * q.amp * w * alpha
        guard env > 0.02, let (a, b) = trimmed(q.from, q.to, ra, rb) else { return }
        let p = min(1, q.p), lean = 0.2 + 0.6 * p
        let g = Gradient(stops: [.init(color: pc.color(0.45 * env * (1 - p * 0.5)), location: 0),
                                 .init(color: pc.color(0.68 * env), location: lean),
                                 .init(color: pc.color(0.25 * env * (0.4 + p)), location: 1)])
        let path = line(a, b), sh = GraphicsContext.Shading.linearGradient(g, startPoint: a, endPoint: b)
        var outer = ctx; outer.opacity = 0.18
        outer.stroke(path, with: sh, style: StrokeStyle(lineWidth: width * 5.8, lineCap: .round))
        var mid = ctx; mid.opacity = 0.42
        mid.stroke(path, with: sh, style: StrokeStyle(lineWidth: width * 2.4, lineCap: .round))
        ctx.stroke(path, with: sh, style: StrokeStyle(lineWidth: width * 1.0, lineCap: .round))
        if sim.dark && env > 0.3 {
            let coreG = Gradient(stops: [.init(color: .white.opacity(0.25 * env), location: 0),
                                         .init(color: .white.opacity(0.65 * env), location: lean),
                                         .init(color: .white.opacity(0.15 * env), location: 1)])
            ctx.stroke(path, with: .linearGradient(coreG, startPoint: a, endPoint: b),
                       style: StrokeStyle(lineWidth: width * 0.45, lineCap: .round))
        }
    }

    /// Tiny points batched by colour and brightness step: one fill instead of one sprite each.
    struct DotBatch {
        var paths: [Path]
        let steps: Int
        init(colors: Int, steps: Int) { self.steps = steps; paths = Array(repeating: Path(), count: colors * steps) }
        mutating func add(_ color: Int, _ alpha: Double, _ x: Double, _ y: Double, _ r: Double, maxAlpha: Double) {
            let s = min(steps - 1, max(0, Int(alpha / maxAlpha * Double(steps))))
            guard alpha > 0.004 else { return }
            paths[color * steps + s].addEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        func alpha(_ step: Int, maxAlpha: Double) -> Double { (Double(step) + 0.5) / Double(steps) * maxAlpha }
    }

    // MARK: dark: the cosmos

    mutating func drawCosmos(size: CGSize) {
        let s = sim, X = s.originX, Y = s.originY, Z = s.Z, t = s.t, rm = s.reduceMotion
        let c = cos(s.rot), sn = sin(s.rot)
        let zh = pow(Z, -0.6), zc = pow(Z, -0.3), gas = s.nebA / (1 + max(0, Z - 1) * 0.7), fd = 1 - 0.45 * s.focus
        // dark line widths: v1 grew with √Z; now they thin slightly as you zoom in
        let dw = pow(Z, -1.15), gs = s.extent / 166
        let full = CGRect(origin: .zero, size: size), R = max(size.width, size.height) * 0.75
        ctx.fill(Path(full), with: .radialGradient(Gradient(stops: [.init(color: Color(red: 18 / 255, green: 15 / 255, blue: 34 / 255), location: 0),
                                                                    .init(color: Color(red: 8 / 255, green: 8 / 255, blue: 16 / 255), location: 0.5),
                                                                    .init(color: Color(red: 2 / 255, green: 2 / 255, blue: 4 / 255), location: 1)]),
                                                   center: CGPoint(x: X, y: Y), startRadius: 0, endRadius: R))
        // 斜贯深空的银河主轴辉光
        if s.nebA > 0.05 {
            var bandGlow = ctx; bandGlow.blendMode = .plusLighter; bandGlow.opacity = 0.22 * s.nebA * s.IB
            bandGlow.translateBy(x: size.width / 2, y: size.height / 2)
            bandGlow.rotate(by: .radians(-0.42 + s.rot * 0.15))
            bandGlow.scaleBy(x: 1.9, y: 0.42)
            let br = max(size.width, size.height) * 0.55
            bandGlow.fill(Path(ellipseIn: CGRect(x: -br, y: -br, width: br * 2, height: br * 2)),
                          with: .radialGradient(Gradient(colors: [RGB(95, 110, 195).color(0.45), RGB(145, 90, 155).color(0.18), .clear]),
                                                center: .zero, startRadius: 0, endRadius: br))
        }
        let base = ctx
        let clear = (1 - s.nebA) * s.IB
        // The star field is a sky, not part of the graph: draw it in screen
        // space so panning or zooming out never reveals its edge.
        let skySpan = hypot(size.width, size.height)
        let skyScale = skySpan / 660
        let bandScale = skySpan / 720
        let cx = Double(size.width) / 2, cy = Double(size.height) / 2 + 4
        let tx = rm ? 0 : s.tiltX, ty = rm ? 0 : s.tiltY
        ctx.blendMode = .plusLighter
        // far stars turn slower than the graph: parallax depth. Bright ones keep their glow sprite;
        // the faint majority are batched into a few paths (v1 drew 1,400 sprites here every frame).
        var faint = DotBatch(colors: temps.count, steps: 4)
        if s.starA > 0.01 {
            for st in s.bgStars {
                let a = st.a + s.rot * st.layer
                let tw = rm ? 1 : 0.7 + 0.3 * sin(t * st.sf + st.ph) * sin(t * st.sf * 0.37 + st.ph * 2.1)
                let px = cx + cos(a) * st.rr * (1 + st.layer * 0.08) * skyScale + tx * (2.5 + st.layer * 5.0), py = cy + sin(a) * st.rr * 0.92 * skyScale + ty * (2.5 + st.layer * 5.0)
                let al = (0.18 + st.m * 0.82) * tw * (0.5 + st.layer) * s.IB * s.starA
                if st.m < 0.18 { faint.add(st.temp, al, px, py, 0.45 + st.m * 1.2, maxAlpha: 0.42) }
                else { sprite(tex.star(temps[st.temp]), px, py, 1.2 + st.m * 7, al) }
            }
        }
        // clear sky: a band of countless tiny stars, and now and then a meteor
        if clear > 0.01 && s.starA > 0.01 {
            let br = s.rot * 0.35, cb = cos(br), sb = sin(br)
            for p in s.band {
                let tw = rm ? 1 : 0.65 + 0.35 * sin(t * p.sf + p.ph)
                let px = cx + (p.x * cb - p.y * sb) * bandScale + tx * 3.5, py = cy + (p.x * sb + p.y * cb) * bandScale + ty * 3.5
                let al = clear * (0.12 + p.m * 0.88) * tw * s.starA
                if p.m < 0.18 { faint.add(p.temp, al, px, py, 0.35 + p.m * 0.9, maxAlpha: 0.42) }
                else { sprite(tex.star(temps[p.temp]), px, py, 0.55 + p.m * 4.2, al) }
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
        for step in 0..<faint.steps {
            for k in temps.indices {
                let p = faint.paths[k * faint.steps + step]
                if !p.isEmpty { ctx.fill(p, with: .color(temps[k].color(faint.alpha(step, maxAlpha: 0.42)))) }
            }
        }
        ctx.translateBy(x: X + tx * 1.4, y: Y + ty * 1.4); ctx.scaleBy(x: Z, y: Z)
        // galactic gas, each topic's breathing nebula, and dust lanes cutting dark veins through them
        tex.ensureDarkBaked()
        let nebulae = tex.nebulae, galaxy = tex.galaxy, dust = tex.dust
        if s.nebA > 0.01 && s.cosmosReadyAlpha > 0.01 && !nebulae.isEmpty && galaxy.count >= 3 && dust.count >= 2 {
            let swirl = 0.0, dScale = 1.0
            let big: [(Double, Double, Double, Double)] = [(520, 0, 0.004, 0.55), (460, 2, -0.006, 0.45), (380, 4, 0.008, 0.35)]
            for (k, b) in big.enumerated() {
                texture(galaxy[k], 0, 0, b.0 * gs * dScale, b.1 + t * b.2 + s.rot * 0.5 - swirl * 0.7, b.3 * gas * fd * s.cosmosReadyAlpha * (rm ? 1 : 0.9 + 0.1 * sin(t * 0.13 + b.1)), blend: .plusLighter)
            }
            for (k, sp) in s.spots.enumerated() {
                let d = s.drift(k), qx = sp.dx + d.x, qy = sp.dy + d.y
                let ang = s.rot - swirl, ca = cos(ang), sa = sin(ang)
                let px = (qx * ca - qy * sa) * dScale, py = (qx * sa + qy * ca) * dScale, br = s.breath(k, 1.3)
                let wk = s.wake.indices.contains(k) ? s.wake[k] : 0
                texture(nebulae[k % nebulae.count], px, py, sp.r * 3.4 * br * (1 + 0.05 * wk), s.nebRot[k].rot + ang + t * s.nebRot[k].dr,
                        0.5 * gas * fd * s.cosmosReadyAlpha * s.spotAlpha[k] * (1 + 0.9 * wk), blend: .plusLighter)
            }
            let dl: [(Double, Double, Double)] = [(420, 0.6, 0.005), (300, 2.4, -0.007)]
            for (k, d) in dl.enumerated() { texture(dust[k], 0, 0, d.0 * gs * dScale, d.1 + t * d.2 + s.rot * 0.7 - swirl * 0.5, 0.75 * s.nebA * s.cosmosReadyAlpha * (0.6 + 0.4 * gas), blend: .normal) }
        }
        // filaments: faint and additive, so dense regions build up light naturally
        var mesh: [Int: Path] = [:]
        for e in s.ea.indices where s.kind[e] == 0 {
            let a = s.ea[e], b = s.eb[e]
            let pa = pt(a), pb = pt(b)
            let mx = (pa.x + pb.x) * 0.5, my = (pa.y + pb.y) * 0.5
            let bd = ((e & 1 == 0) ? 1.0 : -1.0) * (0.06 + Double(e % 5) * 0.018)
            let ctrl = CGPoint(x: mx - (pb.y - pa.y) * bd, y: my + (pb.x - pa.x) * bd)
            let key = s.topic[a] * 2 + (s.wE(e) > 0.75 ? 1 : 0)
            mesh[key, default: Path()].move(to: pa); mesh[key]!.addQuadCurve(to: pb, control: ctrl)
        }
        do {
            var c2 = ctx; c2.opacity = s.IE
            for (key, path) in mesh {
                let col = s.topics[key / 2].dark, lit = key % 2 == 1
                let al = lit ? 0.11 + 0.1 * s.focus : 0.11 * (1 - 0.85 * s.focus)
                if clear > 0.01 { c2.stroke(path, with: .color(col.color(al * 0.28 * clear)), lineWidth: 2.4 * pow(Z, -1.5)) }
                c2.stroke(path, with: .color(col.color(al * (1 + 0.6 * clear))), lineWidth: 0.45 * dw)
            }
            for e in s.ea.indices where s.kind[e] != 0 {
                let ew = s.wE(e); if ew < 0.12 && s.focus > 0.9 { continue }
                let a = s.ea[e], b = s.eb[e], pa = pt(a), pb = pt(b)
                var c3 = ctx; c3.opacity = ew * s.IE
                let g = Gradient(stops: [.init(color: s.nodeColor(a).color(0.09), location: 0), .init(color: RGB(200, 210, 255).color(0.03), location: 0.5), .init(color: s.nodeColor(b).color(0.09), location: 1)])
                var p = Path(); p.move(to: pa)
                let mx = (pa.x + pb.x) / 2, my = (pa.y + pb.y) / 2, bd = s.bend[e]
                p.addQuadCurve(to: pb, control: CGPoint(x: mx - (pb.y - pa.y) * bd, y: my + (pb.x - pa.x) * bd))
                c3.stroke(p, with: .linearGradient(g, startPoint: pa, endPoint: pb), lineWidth: 0.35 * dw)
            }
            // the selected note's links glow
            if let sel = s.selected {
                let sc = s.nodeColor(sel), ps = pt(sel)
                for e in s.adjacency[sel] {
                    let o = s.ea[e] == sel ? s.eb[e] : s.ea[e], po = pt(o)
                    let g = Gradient(colors: [sc.color(0.32 + 0.3 * s.focus), sc.color(0.02 + 0.1 * s.focus)])
                    c2.stroke(line(ps, po), with: .linearGradient(g, startPoint: ps, endPoint: po), lineWidth: 0.7 * dw)
                }
            }
        }
        // cytoplasm motes stream along a slow flow field inside each topic (batched: v1 drew 520 sprites)
        if !rm && s.nebA > 0.01 && !s.spots.isEmpty {
            var motes = DotBatch(colors: wikiGraphTopics.count, steps: 3)
            let mr = 1.6 * zc * pow(Z, -0.6) * 0.55
            for m in s.motes where m.k < s.spots.count {
                let sp = s.spots[m.k], ox = m.ox + sin(t * m.sp + m.ph + m.oy * 0.05) * 6, oy = m.oy + cos(t * m.sp * 0.8 + m.ph + m.ox * 0.05) * 6
                let br = s.breath(m.k, 1.3), d = s.drift(m.k), lx = sp.dx + ox * br + d.x, ly = sp.dy + oy * br + d.y
                let wk = s.wake.indices.contains(m.k) ? s.wake[m.k] : 0
                motes.add(sp.topic, (0.12 + 0.1 * sin(t * 1.7 + m.ph)) * gas * fd * s.spotAlpha[m.k] * (1 + 1.2 * wk), lx * c - ly * sn, lx * sn + ly * c, mr, maxAlpha: 0.22)
            }
            for step in 0..<motes.steps {
                for k in wikiGraphTopics.indices {
                    let p = motes.paths[k * motes.steps + step]
                    if !p.isEmpty { ctx.fill(p, with: .color(wikiGraphTopics[k].dark.color(motes.alpha(step, maxAlpha: 0.22)))) }
                }
            }
        }
        // firing
        for q in s.pulses { pulse(q, q.from == s.hub ? hubDarkStar : s.topics[s.topic[q.from]].dark, width: 1.1 * dw, alpha: 1) }
        // notes as stars: bloom + crisp core, scintillating; the brightest carry diffraction spikes; up close a clean disc
        let crisp = min(1, max(0, (Z - 1.15) / 1.2))
        for i in s.rx.indices {
            let w = s.wN(i); if w < 0.03 { continue }
            let nc = s.nodeColor(i), b = s.bright[i] * (0.78 + 0.22 * s.depthZ[i]) * (1 + 0.16 * s.tide(s.rx[i], s.ry[i]))
            let g = max(s.glow[i], s.primed(i)), isHub = i == s.hub
            let base = s.radius[i] * (isHub ? 1.15 : 1) * (1 + 0.3 * g) * (i == s.selected ? 1.5 : 1) * (1 + 0.08 * s.swell[i])
            let coreR = base * zc, halo = base * (s.core[i] || isHub ? 8 : 4.6) * (1 + 1.2 * g) * zh
            guard onScreen(i, max(halo, 36 * zh)) else { continue }
            sprite(tex.bloom(nc), s.x[i], s.y[i], halo, min(1, (0.13 + 0.14 * b) * (0.7 + 1.1 * g)) * w)
            sprite(tex.star(nc), s.x[i], s.y[i], coreR * 4.6 * (1 - 0.35 * crisp), min(1, 0.66 * b + 0.45 * g) * w)
            if crisp > 0 {
                let r0 = coreR * 0.95
                var cd = ctx; cd.opacity = crisp * w * min(1, 0.55 + 0.4 * b + 0.3 * g)
                cd.fill(Path(ellipseIn: CGRect(x: s.x[i] - r0, y: s.y[i] - r0, width: r0 * 2, height: r0 * 2)), with: .color(nc.color()))
                cd.fill(Path(ellipseIn: CGRect(x: s.x[i] - r0 * 0.12 - r0 * 0.42, y: s.y[i] - r0 * 0.12 - r0 * 0.42, width: r0 * 0.84, height: r0 * 0.84)), with: .color(.white.opacity(0.9)))
            }
            if s.core[i] || isHub || g > 0.5 {
                let L = (isHub ? 28 : s.core[i] ? 14 : 9.5) * (0.6 + 0.6 * g + 0.2 * b) * zh, al = (isHub ? 0.54 : 0.30) * (0.6 + 0.8 * g) * b * w
                let dirs: [(Double, Double)] = [(1, 0), (0, 1), (0.707, 0.707), (-0.707, 0.707)]
                for (idx, (ux, uy)) in dirs.prefix(isHub || g > 0.6 ? 4 : 2).enumerated() {
                    let sl = idx >= 2 ? L * 0.46 : L
                    let a = CGPoint(x: s.x[i] - ux * sl, y: s.y[i] - uy * sl), bpt = CGPoint(x: s.x[i] + ux * sl, y: s.y[i] + uy * sl)
                    let gr = Gradient(stops: [.init(color: nc.color(0), location: 0), .init(color: nc.color(al * 0.55), location: 0.35), .init(color: .white.opacity(al), location: 0.5), .init(color: nc.color(al * 0.55), location: 0.65), .init(color: nc.color(0), location: 1)])
                    ctx.stroke(line(a, bpt), with: .linearGradient(gr, startPoint: a, endPoint: bpt), lineWidth: (idx < 2 ? 0.6 : 0.4) * dw)
                }
            }

        }

        // soft vignette, in screen space
        var v = base; v.blendMode = .normal
        v.fill(Path(full), with: .radialGradient(Gradient(colors: [.black.opacity(0), .black.opacity(0.55)]),
                                                 center: CGPoint(x: size.width / 2, y: size.height / 2),
                                                 startRadius: min(size.width, size.height) * 0.35, endRadius: max(size.width, size.height) * 0.72))
        drawLabels(base, size: size)
    }

    // MARK: labels

    /// Map-style labels, in screen space.
    /// - Type follows zoom: 8pt at 1× (7.4 with «全部标签»), +2.6pt per doubling, max 12pt; below ~6pt it fades out,
    ///   so zooming out thins the text instead of piling it up.
    /// - Labels never overlap each other, the selected note's card, or the bigger notes; each tries four spots
    ///   (right, left, below, above). «全部标签» lifts the count cap and the core-only rule, not the overlap rule.
    /// - Hysteresis: what is shown keeps its spot and is placed first, so panning and the slow spin don't flicker.
    /// - Fade in 1/6 s, out 1/14 s. At most 24 new bitmaps per frame.
    mutating func drawLabels(_ base: GraphicsContext, size: CGSize) {
        let s = sim, n = s.rx.count
        guard s.labelsOn, n > 0, s.labelVis.count == n else { return }
        let dt = max(0, min(0.05, s.t - s.lastLabelTime)); s.lastLabelTime = s.t
        guard s.labelAlpha > 0.02 else { return }
        let lc = WikiGraphLabelCache.shared, buckets = WikiGraphLabelCache.buckets
        let W = Double(size.width), H = Double(size.height), Z = s.Z
        let X = s.originX + (s.dark ? 0 : s.tiltX * 0.5), Y = s.originY + (s.dark ? 0 : s.tiltY * 0.5)   // labels: least parallax
        let fsBase = min(12, (s.allLabels ? 7.4 : 8) + 2.6 * log2(Z))
        let cap = s.allLabels || Z >= 2 ? Int.max : (Z >= 1.2 ? 60 : 30)
        var occ: [CGRect] = []; occ.reserveCapacity(256)
        var want = [Bool](repeating: false, count: n)
        var placed = 0
        let names: (Int) -> String = { i in lc.short(s.displayName(i)) }
        func strong(_ i: Int) -> Bool { s.core[i] || i == s.hub }
        // the hub and core notes keep a small legible label even zoomed far out (a big vault fits below 0.5×)
        func fontSize(_ i: Int) -> Double { strong(i) ? max(6.4, fsBase + 0.7) : fsBase }
        func nodeR(_ i: Int) -> Double { s.dark ? s.radius[i] * pow(Z, 0.7) : s.cellRadius(i) * Z * (s.cellA > 0.5 ? 1 : 0.5) }
        func box(_ i: Int, _ slot: Int) -> CGRect {
            let fs = fontSize(i), b = WikiGraphLabelCache.bucket(for: fs)
            let tw = lc.width(names(i), bucket: b) * fs / buckets[b], th = fs * 1.25
            let sx = X + s.x[i] * Z, sy = Y + s.y[i] * Z, nr = nodeR(i) + 2.5
            switch slot {
            case 1: return CGRect(x: sx - nr - tw, y: sy - th / 2, width: tw, height: th)
            case 2: return CGRect(x: sx - tw / 2, y: sy + nr, width: tw, height: th)
            case 3: return CGRect(x: sx - tw / 2, y: sy - nr - th, width: tw, height: th)
            default: return CGRect(x: sx + nr, y: sy - th / 2, width: tw, height: th)
            }
        }
        func tryPlace(_ i: Int) {
            guard placed < cap, i != s.selected, s.app[i] >= 0.4, s.wN(i) >= 0.3 else { return }
            if !s.allLabels, Z < 1.2, !strong(i), s.level[i] != 1 { return }
            guard fontSize(i) >= 5.6 else { return }
            let sx = X + s.x[i] * Z, sy = Y + s.y[i] * Z
            guard sx > -60, sx < W + 60, sy > -30, sy < H + 30 else { return }
            let slots = s.labelShown[i] ? [s.labelSlot[i], 0, 1, 2, 3] : [0, 1, 2, 3]
            for slot in slots {
                let r = box(i, slot).insetBy(dx: -1.5, dy: -1)
                guard r.maxX > 0, r.minX < W, r.maxY > 0, r.minY < H else { continue }
                if occ.contains(where: { $0.intersects(r) }) { continue }
                occ.append(r); want[i] = true; s.labelSlot[i] = slot; placed += 1
                return
            }
        }
        if let card = s.labelRect { occ.append(card) }
        if let sel = s.selected {
            let r = nodeR(sel), sx = X + s.x[sel] * Z, sy = Y + s.y[sel] * Z
            occ.append(CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2))
        }
        // the selected note's links get first claim on space
        if s.focus > 0.5 { for i in s.labelOrder where s.level[i] == 1 { tryPlace(i) } }
        // then every visible note big enough to matter becomes an obstacle (its middle, not its whole halo)
        for i in 0..<n where !want[i] {
            let r = s.dark ? s.radius[i] * pow(Z, 0.7) * 1.3 : nodeR(i)
            guard r >= 3.2 || i == s.selected else { continue }
            let sx = X + s.x[i] * Z, sy = Y + s.y[i] * Z
            guard sx > -20, sx < W + 20, sy > -20, sy < H + 20 else { continue }
            let k = r * 0.6
            occ.append(CGRect(x: sx - k, y: sy - k, width: k * 2, height: k * 2))
        }
        for i in s.labelOrder where s.labelShown[i] && !want[i] && (s.focus < 0.5 || s.level[i] <= 2) { tryPlace(i) }
        for i in s.labelOrder where !want[i] { tryPlace(i) }

        let up = min(1, dt * 6), down = min(1, dt * 14)
        var budget = 24
        for i in 0..<n {
            s.labelShown[i] = want[i]
            s.labelVis[i] += ((want[i] ? 1 : 0) - s.labelVis[i]) * (want[i] ? up : down)
            if s.reduceMotion { s.labelVis[i] = want[i] ? 1 : 0 }
            guard s.labelVis[i] > 0.02, want[i] || s.labelVis[i] >= 0.5 else { continue }
            let fs = fontSize(i), b = WikiGraphLabelCache.bucket(for: fs), text = names(i), st = strong(i)
            var entry = lc.cached(text, bucket: b, dark: s.dark, strong: st)
            if entry == nil, budget > 0 { entry = lc.bake(text, bucket: b, dark: s.dark, strong: st); budget -= 1 }
            guard let e = entry else { continue }
            let r = box(i, s.labelSlot[i]), k = fs / buckets[b], pad = Double(e.pad) * k
            let alpha = s.labelVis[i] * s.labelAlpha * smooth((fs - 5.6) / 1.0) * min(1, s.wN(i) * 1.1)
            guard alpha > 0.01 else { continue }
            var c = base; c.opacity = alpha
            c.draw(img(e.image), in: CGRect(x: r.minX - pad, y: r.minY + fs * 0.1 - pad,
                                            width: Double(e.size.width) * k, height: Double(e.size.height) * k))
        }
    }

    // MARK: light: cells, or clear dots

    mutating func drawLight(size: CGSize) {
        let s = sim, Z = s.Z, t = s.t, rm = s.reduceMotion
        let base = ctx
        // 显微镜聚光灯背光（中心暖亮透光，四周极淡冷灰收边）
        let full = CGRect(origin: .zero, size: size), R = max(size.width, size.height) * 0.78
        ctx.fill(Path(full), with: .radialGradient(Gradient(stops: [.init(color: Color.white.opacity(0.48), location: 0),
                                                                    .init(color: Color.white.opacity(0.12), location: 0.55),
                                                                    .init(color: Color(red: 215 / 255, green: 210 / 255, blue: 202 / 255).opacity(0.22), location: 1)]),
                                                   center: CGPoint(x: s.originX, y: s.originY), startRadius: 0, endRadius: R))

        ctx.translateBy(x: s.originX, y: s.originY); ctx.scaleBy(x: Z, y: Z)
        // stains thin out as you zoom in, so a close look stays clean
        let thin = 1 / (1 + max(0, Z - 1) * 0.45)
        // stain: each topic sits in a soft watercolour wash of its own dye (art1: wet edge, backruns, separation,
        // sparse granulation baked in). The washes are liquid: they follow the cells' rotation with a viscous lag
        // (rotW), a stir drags them on a spring, a waking island's edge bleeds out a little (wet-in-wet), and a fast
        // hand spin smears them faintly along the turn.
        let world = ctx
        tex.ensureLightBaked()
        let stains = tex.stains, bleeds = tex.bleeds
        if s.cellA > 0.01 && s.washReadyAlpha > 0.01 && !stains.isEmpty {
            let cw = cos(s.rotW), sw = sin(s.rotW), wo = par(3)
            ctx.translateBy(x: wo.x, y: wo.y)
            let sm = rm ? 0 : smooth((abs(s.fling) - 0.5) / 2), sd = (s.fling < 0 ? 1.0 : -1.0) * min(0.07, abs(s.fling) * 0.022)
            for (k, sp) in s.spots.enumerated() {
                let d = s.drift(k), qx = sp.dx + d.x, qy = sp.dy + d.y
                let ox = s.washOX.indices.contains(k) ? s.washOX[k] : 0, oy = s.washOY.indices.contains(k) ? s.washOY[k] : 0
                let px = qx * cw - qy * sw + ox, py = qx * sw + qy * cw + oy
                let br = s.breath(k, 1.15)
                let wk = s.wake.indices.contains(k) ? s.wake[k] : 0, we = s.wet.indices.contains(k) ? s.wet[k] : 0
                let iScale = 1.0, iAlpha = 1.0, iBleed = 0.0
                let effWe = max(we, iBleed)
                let sz = sp.r * 3.1 * br * iScale * (1 + 0.04 * wk + 0.035 * effWe), ang = Double(k) * 1.3 + s.rotW + s.islandSpin(k)
                let count = s.groups.indices.contains(k) ? s.groups[k].count : 1
                let density = 0.55 + 0.55 * smooth(Double(count) / 35.0)
                let al = 0.64 * density * (1 - 0.5 * s.focus) * s.cellA * s.washReadyAlpha * s.spotAlpha[k] * iAlpha * thin * (1 + 0.85 * wk)
                let img = stains[k % stains.count]
                if sm > 0.01 {
                    for (m, wt) in [(1.0, 0.3), (2.0, 0.18)] {
                        let a2 = s.rotW + sd * m, c2 = cos(a2), s2 = sin(a2)
                        texture(img, qx * c2 - qy * s2 + ox, qx * s2 + qy * c2 + oy, sz, ang + sd * m, al * wt * sm, blend: .normal)
                    }
                }
                texture(img, px, py, sz, ang, al * (1 - 0.45 * sm), blend: .normal)
                if effWe > 0.02 && !bleeds.isEmpty {
                    texture(bleeds[k % bleeds.count], px, py, sz * (1.01 + 0.06 * effWe), ang,
                            0.55 * effWe * (1 - 0.5 * s.focus) * s.cellA * s.washReadyAlpha * s.spotAlpha[k] * iAlpha * thin, blend: .normal)
                }
            }
            // stir: soft pigment drags behind the finger, fading over 1.5 s
            for q in s.streaks where s.spots.indices.contains(q.k) {
                let life = 1 - q.age / 1.5, col = wikiGraphTopics[s.spots[q.k].topic % wikiGraphTopics.count].rgb
                let L = (10 + 9 * q.v) * (1 + 0.3 * q.age), Wd = 6.5
                var c = ctx; c.blendMode = .multiply; c.opacity = s.IB
                c.translateBy(x: q.x - q.dx * L * 0.35, y: q.y - q.dy * L * 0.35); c.rotate(by: .radians(atan2(q.dy, q.dx))); c.scaleBy(x: L / Wd, y: 1)
                c.fill(Path(ellipseIn: CGRect(x: -Wd, y: -Wd, width: Wd * 2, height: Wd * 2)),
                       with: .radialGradient(Gradient(colors: [col.color(0.13 * life * life * q.s), col.color(0)]), center: .zero, startRadius: 0, endRadius: Wd))
            }
            ctx = world
        }
        if s.cellA < 0.99 {   // calm pastel washes for the clear-dot look (with tilt parallax)
            let wo = par(3)
            var c = ctx; c.opacity = s.IB; c.translateBy(x: wo.x, y: wo.y)
            for (k, sp) in s.spots.enumerated() {
                let d = s.drift(k), qx = sp.dx + d.x, qy = sp.dy + d.y
                let px = qx * cos(s.rot) - qy * sin(s.rot), py = qx * sin(s.rot) + qy * cos(s.rot)
                let R0 = sp.r * 1.7 * s.breath(k, 1.3), col = wikiGraphTopics[sp.topic].rgb
                let a = (1 - s.cellA) * (1 - 0.5 * s.focus) * s.spotAlpha[k] * (1 + 0.6 * (s.wake.indices.contains(k) ? s.wake[k] : 0))
                c.fill(Path(ellipseIn: CGRect(x: px - R0, y: py - R0, width: R0 * 2, height: R0 * 2)),
                       with: .radialGradient(Gradient(stops: [.init(color: col.color(0.11 * a), location: 0), .init(color: col.color(0.04 * a), location: 0.6), .init(color: col.color(0), location: 1)]),
                                             center: CGPoint(x: px, y: py), startRadius: 0, endRadius: R0))
            }
        }
        // links end at the membranes (v1 ran them into the middle of each translucent cell)
        let lo = par(1.2)
        ctx.translateBy(x: lo.x, y: lo.y)   // links: parallax layer
        let cellMode = s.cellA > 0.5
        let zd = pow(Z, -0.45)
        func endR(_ i: Int) -> Double { cellMode ? s.cellRadius(i) * 0.92 : s.radius[i] * zd * 1.4 }
        // mesh per topic, multiplied like dye
        var mesh: [Int: Path] = [:]
        for e in s.ea.indices where s.kind[e] == 0 {
            guard let (a, b) = trimmed(s.ea[e], s.eb[e], endR(s.ea[e]), endR(s.eb[e])) else { continue }
            let mx = (a.x + b.x) * 0.5, my = (a.y + b.y) * 0.5
            let bd = ((e & 1 == 0) ? 1.0 : -1.0) * (0.06 + Double(e % 5) * 0.018)
            let ctrl = CGPoint(x: mx - (b.y - a.y) * bd, y: my + (b.x - a.x) * bd)
            let key = s.topic[s.ea[e]] * 2 + (s.wE(e) > 0.75 ? 1 : 0)
            mesh[key, default: Path()].move(to: a); mesh[key]!.addQuadCurve(to: b, control: ctrl)
        }
        do {
            var c = ctx; c.opacity = s.IE; c.blendMode = .multiply
            for (key, path) in mesh {
                let lit = key % 2 == 1
                c.stroke(path, with: .color(s.topics[key / 2].rgb.scaled(0.82).color((lit ? 0.38 + 0.15 * s.focus : 0.38 * (1 - 0.85 * s.focus)) * zoomInk)),
                         style: StrokeStyle(lineWidth: lw(0.42), lineCap: .round))
            }
        }
        // bridges between topics, and the hub's links (v1 left the hub's links out in light mode)
        for e in s.ea.indices where s.kind[e] != 0 {
            let ew = s.wE(e); if ew < 0.12 && s.focus > 0.9 { continue }
            let a = s.ea[e], b = s.eb[e]
            guard let (pa, pb) = trimmed(a, b, endR(a), endR(b)) else { continue }
            var c = ctx; c.opacity = ew * s.IE
            var p = Path(); p.move(to: pa)
            let mx = (pa.x + pb.x) / 2, my = (pa.y + pb.y) / 2, bd = s.bend[e]
            p.addQuadCurve(to: pb, control: CGPoint(x: mx - (pb.y - pa.y) * bd, y: my + (pb.x - pa.x) * bd))
            c.stroke(p, with: .linearGradient(Gradient(colors: [s.nodeColor(a).color(0.16 * zoomInk), s.nodeColor(b).color(0.16 * zoomInk)]), startPoint: pa, endPoint: pb),
                     style: StrokeStyle(lineWidth: lw(0.3), lineCap: .round))
        }
        if let sel = s.selected {   // selected note's links, drawn darker
            var c = ctx; c.opacity = s.IE
            let sc = s.nodeColor(sel)
            for e in s.adjacency[sel] {
                let o = s.ea[e] == sel ? s.eb[e] : s.ea[e]
                guard let (ps, po) = trimmed(sel, o, endR(sel), endR(o)) else { continue }
                c.stroke(line(ps, po), with: .linearGradient(Gradient(colors: [sc.color(0.38 + 0.25 * s.focus), sc.color(0.06 + 0.14 * s.focus)]), startPoint: ps, endPoint: po),
                         style: StrokeStyle(lineWidth: lw(0.6), lineCap: .round))
            }
        }
        // dust ring, batched (v1: 900 separate fills) and kept fine when zoomed in
        let links = ctx, dO = par(5)
        ctx = world; ctx.translateBy(x: dO.x, y: dO.y)   // dust ring: deepest parallax layer
        let dr = s.rot * 0.85, dz = pow(Z, -0.6)
        var dust = DotBatch(colors: 10, steps: 5)
        for i in s.dA.indices {
            let a = s.dA[i] + dr + (rm ? 0 : sin(t * 0.28 + s.dPh[i]) * 0.006)
            let rr = s.dR[i] + (rm ? 0 : sin(t * 0.22 + s.dPh[i] * 1.7) * 1.4)
            let tw = rm ? 1 : 0.75 + 0.25 * sin(t * 1.1 + s.dPh[i] * 3)
            dust.add(s.dTopic[i] + 1, s.dAlpha[i] * tw * s.IB, cos(a) * rr, sin(a) * rr, s.dSize[i] * dz, maxAlpha: 0.6)
        }
        for step in 0..<dust.steps {
            for k in 0..<10 {
                let p = dust.paths[k * dust.steps + step]
                if !p.isEmpty { ctx.fill(p, with: .color((k == 0 ? dustGray : wikiGraphTopics[k - 1].rgb).color(dust.alpha(step, maxAlpha: 0.6)))) }
            }
        }
        ctx = links

        // firing: cells warm their links; clear dots just get a faint ink line
        if s.cellA > 0.01 {
            for q in s.pulses { pulse(q, q.from == s.hub ? hubLight : s.topics[s.topic[q.from]].rgb, width: lw(1), alpha: s.cellA, ra: endR(q.from), rb: endR(q.to)) }
        }
        if s.cellA < 0.99 {
            for q in s.pulses {
                let env = Self.envelope(q.p) * q.amp * min(s.wN(q.from), s.wN(q.to)) * (1 - s.cellA)
                guard env > 0.02, let (a, b) = trimmed(q.from, q.to, endR(q.from), endR(q.to)) else { continue }
                let col = (q.from == s.hub ? hubLight : s.topics[s.topic[q.from]].rgb).scaled(0.62)
                ctx.stroke(line(a, b), with: .color(col.color(0.22 * env)), style: StrokeStyle(lineWidth: lw(0.6), lineCap: .round))
            }
        }
        // notes: living cells, far ones first, or clear flat dots
        ctx = world
        for i in s.zOrder where i != s.hub {
            let w = s.wN(i); if w < 0.03 { continue }
            let cellBase = ctx, co = par(1.2 + 0.9 * s.depthZ[i])
            ctx.translateBy(x: co.x, y: co.y)   // cells: parallax by depth
            let nc = s.topics[s.topic[i]].rgb, g = max(s.glow[i], s.primed(i)), sel = i == s.selected
            let tw = rm ? 0 : sin(t * s.tf[i] + s.tp[i]) * 0.5 + sin(t * s.tf[i] * 2.3 + s.tp[i] * 1.7) * 0.5
            if s.cellA > 0.01 {
                let rad = s.cellRadius(i) * (1 + 0.04 * tw) * (1 + 0.22 * g) * (sel ? 1.45 : 1)
                guard onScreen(i, rad * 2.6) else { ctx = cellBase; continue }
                if g > 0.05 {
                    let hr = rad * 2.6
                    var c = ctx; c.opacity = s.cellA
                    c.fill(Path(ellipseIn: CGRect(x: s.x[i] - hr, y: s.y[i] - hr, width: hr * 2, height: hr * 2)),
                           with: .radialGradient(Gradient(colors: [nc.color(0.3 * g), nc.color(0)]), center: pt(i), startRadius: rad * 0.4, endRadius: hr))
                }
                let al = min(1, (0.9 + 0.1 * s.depthZ[i]) * (0.9 + 0.1 * s.bright[i]) * (1 + 0.1 * max(0, s.tide(s.rx[i], s.ry[i]))) + 0.4 * g) * w
                drawCell(i, rad, nc, nc.scaled(0.62), al * s.cellA, glow: g)
            }
            if s.cellA < 0.99 {
                drawDot(i, s.radius[i] * (1 + 0.1 * s.depthZ[i]) * (1 + 0.03 * tw) * (sel ? 1.5 : 1), nc, min(1, 0.78 + 0.22 * s.bright[i]) * w * (1 - s.cellA), g * 0.8)
            }
            ctx = cellBase
        }
        ctx = links
        let h = s.hub, hr = s.cellRadius(h) * (1 + 0.12 * s.glow[h])
        if s.glow[h] > 0.05 {
            ctx.fill(Path(ellipseIn: CGRect(x: s.x[h] - hr * 2.6, y: s.y[h] - hr * 2.6, width: hr * 5.2, height: hr * 5.2)),
                     with: .radialGradient(Gradient(colors: [hubLight.color(0.28 * s.glow[h]), hubLight.color(0)]), center: pt(h), startRadius: hr * 0.4, endRadius: hr * 2.6))
        }

        if s.wN(h) > 0.05 {
            let hb = hr * 3.2
            ctx.fill(Path(ellipseIn: CGRect(x: s.x[h] - hb, y: s.y[h] - hb, width: hb * 2, height: hb * 2)),
                     with: .radialGradient(Gradient(colors: [hubCell.color(0.14 * s.wN(h)), hubCell.color(0)]), center: pt(h), startRadius: hr * 0.5, endRadius: hb))
        }
        if s.cellA > 0.01 { drawCell(h, hr, hubCell, hubNucleus, s.wN(h) * s.cellA, glow: s.glow[h]) }
        if s.cellA < 0.99 { drawDot(h, s.radius[h], hubLight, s.wN(h) * (1 - s.cellA), s.glow[h] * 0.6) }
        ctx = world
        drawLabels(base, size: size)
    }

    mutating func drawCell(_ i: Int, _ rad: Double, _ rgb: RGB, _ nucleus: RGB, _ alpha: Double, glow g: Double) {
        guard alpha > 0.003 else { return }
        let s = sim, rm = s.reduceMotion
        let asp = rm ? 1 : 1 + 0.09 * sin(s.t * 0.55 + s.phase[i] * 3), ang = s.phase[i] + (rm ? 0 : s.t * 0.08) + s.rot
        let r = img(tex.cell(rgb, variant: i % 3))
        var c = ctx; c.opacity = min(1, alpha)
        c.translateBy(x: s.x[i], y: s.y[i]); c.rotate(by: .radians(ang)); c.scaleBy(x: rad * asp / 34, y: rad / asp / 34)
        c.draw(r, in: CGRect(x: -36, y: -36, width: 72, height: 72))
        // activation: the cytoplasm fills with dye from the inside
        if g > 0.03 {
            c.fill(Path(ellipseIn: CGRect(x: -33, y: -33, width: 66, height: 66)),
                   with: .radialGradient(Gradient(stops: [.init(color: rgb.color(0.46 * g), location: 0), .init(color: rgb.color(0.3 * g), location: 0.72), .init(color: rgb.color(0), location: 1)]),
                                         center: .zero, startRadius: 0, endRadius: 33))
        }
        let nx = s.nucX[i], ny = s.nucY[i]
        c.draw(img(tex.nucleus(nucleus)), in: CGRect(x: nx - 12, y: ny - 12, width: 24, height: 24))
        // up close the membrane, its inner leaflet and the nuclear envelope become crisp vector lines
        let screenR = rad * s.Z, crisp = smooth((screenR - 2.5) / 8)
        if crisp > 0 {
            let u = 34 / (rad * s.Z)   // local units per screen point
            c.stroke(Path(ellipseIn: CGRect(x: -31.2, y: -31.2, width: 62.4, height: 62.4)), with: .color(nucleus.color((0.26 + 0.4 * g) * crisp)), lineWidth: 0.55 * u)
            c.stroke(Path(ellipseIn: CGRect(x: -28.2, y: -28.2, width: 56.4, height: 56.4)), with: .color(nucleus.color(0.1 * crisp)), lineWidth: 0.5 * u)
            c.stroke(Path(ellipseIn: CGRect(x: nx - 10.4, y: ny - 10.4, width: 20.8, height: 20.8)), with: .color(nucleus.color(0.34 * crisp)), lineWidth: 0.45 * u)
            let tiltShift = rm ? 0 : (s.tiltX * 0.22 - s.tiltY * 0.18)
            var arc = Path()
            arc.addArc(center: .zero, radius: 29.3, startAngle: .radians(.pi * 1.08 + tiltShift), endAngle: .radians(.pi * 1.6 + tiltShift), clockwise: false)
            c.stroke(arc, with: .color(.white.opacity(0.75 * crisp)), style: StrokeStyle(lineWidth: 0.75 * u, lineCap: .round))
        }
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
            if #available(iOS 26, *) {
                if contentPopGesture == nil {
                    guard let gesture = navigation.interactiveContentPopGestureRecognizer
                    else { return }
                    contentPopGesture = gesture
                    contentPopWasEnabled = gesture.isEnabled
                }
                contentPopGesture?.isEnabled = false
            }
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
            TimelineView(.animation(minimumInterval: nil, paused: !isActive)) { tl in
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
            updateMotion()
        }
        .onDisappear { sim.onOpen = nil; WikiGraphMotion.shared.stop() }
        .onChange(of: reduceMotion) { _, v in sim.reduceMotion = v; updateMotion() }
        .onChange(of: isActive) { _, _ in updateMotion() }
        .onChange(of: scheme) { _, _ in updateMotion() }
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

    /// 选中节点的标签：毛玻璃质感胶囊 + 主题色点 + 1 物理像素发丝线。
    private func selectedLabel(_ i: Int) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(sim.nodeColor(i).color())
                .frame(width: 6, height: 6)
            Text(sim.displayName(i))
                .font(WikiStyle.font(11, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                // Explicit width: a lone maxWidth in the ZStack eats all 240pt,
                // which stretched a five-letter title across the screen.
                .frame(width: sim.labelCardTextWidth, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    scheme == .dark
                        ? Color.white.opacity(0.22)
                        : WikiStyle.cardBorder(scheme),
                    lineWidth: 1 / UIScreen.main.scale
                )
        )
        .shadow(
            color: .black.opacity(scheme == .dark ? 0.42 : 0.09),
            radius: 7,
            x: 0,
            y: 3
        )
        .allowsHitTesting(false)
    }

    /// Tilt runs while the graph is active on screen with Reduce Motion off (both light and dark modes).
    private func updateMotion() {
        if isActive && !reduceMotion { WikiGraphMotion.shared.start(sim) } else { WikiGraphMotion.shared.stop() }
    }

    /// Keep the touch layer's tap target in sync with the drawn card.
    private func updateLabelRect() {
        guard let sel = sim.selected, sim.Z >= 0.35, sim.labelAlpha > 0.02 else {
            sim.labelRect = nil
            sim.labelCardTextWidth = 0
            return
        }
        let title = sim.displayName(sel)
        let width: CGFloat
        let lineH: CGFloat
        if sim.cachedSelIndex == sel && sim.cachedSelTitle == title {
            width = sim.labelCardTextWidth
            lineH = sim.cachedSelLineH
        } else {
            let base = UIFont(name: "AnthropicSansMobileVariable-TextRegular", size: 11)
                ?? UIFont.systemFont(ofSize: 11, weight: .medium)
            let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: base)
            // 4pt of slack: SwiftUI renders the medium weight a hair wider than
            // this regular-weight measurement, and an exact frame would truncate
            // a short title that should have fit.
            width = min((title as NSString).size(withAttributes: [.font: font]).width + 4, 240)
            lineH = font.lineHeight
            sim.cachedSelIndex = sel; sim.cachedSelTitle = title; sim.cachedSelLineH = lineH
        }
        sim.labelCardTextWidth = width
        sim.labelRect = CGRect(
            x: CGFloat(sim.originX + sim.x[sel] * sim.Z + 6),
            y: CGFloat(sim.originY + sim.y[sel] * sim.Z + 8),
            width: width + 37,
            height: lineH + 16
        )
    }
}

extension WikiGraphSim {
    /// Called once per frame before drawing.
    func prepare(size: CGSize, dark: Bool, now: Date) {
        self.size = size; self.dark = dark
        if needsFit, size.width > 0, size.height > 0 { Z = zFit; needsFit = false }
        advance(to: now)
    }
}

// MARK: - Tilt (light-mode parallax)

/// Device tilt for the light-mode parallax: CoreMotion device-motion gravity at 30 Hz, low-passed, measured against a
/// baseline that re-centres slowly (~8 s), so any comfortable holding angle reads as neutral and only changes of tilt
/// shift the layers. Runs only while the graph is on screen, in light mode, with Reduce Motion off.
final class WikiGraphMotion {
    static let shared = WikiGraphMotion()
    private let manager = CMMotionManager()
    private var hasBase = false, baseX = 0.0, baseY = 0.0, lpX = 0.0, lpY = 0.0
    private weak var sim: WikiGraphSim?

    func start(_ sim: WikiGraphSim) {
        self.sim = sim
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        hasBase = false
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let g = motion?.gravity, let sim = self.sim else { return }
            if !self.hasBase { self.hasBase = true; self.baseX = g.x; self.baseY = g.y; self.lpX = g.x; self.lpY = g.y }
            self.lpX += (g.x - self.lpX) * 0.25; self.lpY += (g.y - self.lpY) * 0.25
            self.baseX += (self.lpX - self.baseX) * 0.004; self.baseY += (self.lpY - self.baseY) * 0.004
            sim.tiltTargetX = max(-1, min(1, (self.lpX - self.baseX) / 0.22))
            sim.tiltTargetY = max(-1, min(1, -(self.lpY - self.baseY) / 0.22))
        }
    }

    func stop() {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
        sim?.tiltTargetX = 0; sim?.tiltTargetY = 0
    }
}
