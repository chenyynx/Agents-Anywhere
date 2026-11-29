import Foundation
import SwiftUI

// 纸张物件：文件夹、折角纸页、封蜡。
// 画法向 Claude 官方的信封靠：淡铅笔线、暖纸色、一枚陶土色封蜡。

// MARK: - Shape helpers

extension Path {
    /// 连续曲率圆角：沿 a → c → b 走，在角点 c 附近拐弯。
    /// a、b 取离角点 1.2r 的位置，控制点收在 0.7 处，比四分之一圆更「软」（类 iOS 连续圆角）。
    mutating func wikiRoundCorner(from a: CGPoint, corner c: CGPoint, to b: CGPoint) {
        addLine(to: a)
        addCurve(
            to: b,
            control1: CGPoint(x: a.x + (c.x - a.x) * 0.7, y: a.y + (c.y - a.y) * 0.7),
            control2: CGPoint(x: b.x + (c.x - b.x) * 0.7, y: b.y + (c.y - b.y) * 0.7)
        )
    }

    /// 文件夹标签页的 S 形肩：水平进、水平出，中间斜着爬/落 `dy`。
    mutating func wikiShoulder(to end: CGPoint, ease: CGFloat) {
        let start = currentPoint ?? end
        addCurve(
            to: end,
            control1: CGPoint(x: start.x + ease, y: start.y),
            control2: CGPoint(x: end.x - ease, y: end.y)
        )
    }
}

// MARK: - Folder shapes

/// 文件夹卡片的外轮廓：左上角立着一个标签页。
///
/// 标签右肩是一条 S 形斜坡（凹进去再凸出来），不是直角；所有圆角是连续曲率。
/// 尺寸参数与原来一致：`tabWidth` 仍是标签页的名义宽度。
struct WikiFolderShape: InsettableShape {
    var tabWidth: CGFloat = 84
    var tabHeight: CGFloat = 24
    var corner: CGFloat = 20
    var tabCorner: CGFloat = 10
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> WikiFolderShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let body = min(corner, min(r.width, r.height) / 3)
        let tabR = min(tabCorner, min(tabHeight, tabWidth) / 2)
        let tw = min(tabWidth, r.width * 0.62)
        let shoulder = min(11, tabHeight * 0.5)
        let bodyY = r.minY + tabHeight

        var path = Path()
        path.move(to: CGPoint(x: r.minX, y: bodyY))
        // 标签页左上角
        path.wikiRoundCorner(
            from: CGPoint(x: r.minX, y: r.minY + tabR * 1.2),
            corner: CGPoint(x: r.minX, y: r.minY),
            to: CGPoint(x: r.minX + tabR * 1.2, y: r.minY)
        )
        // 标签页顶边 → 右肩 S 形斜坡 → 落回主体上沿
        path.addLine(to: CGPoint(x: r.minX + tw - shoulder, y: r.minY))
        path.wikiShoulder(
            to: CGPoint(x: r.minX + tw + shoulder * 0.9, y: bodyY),
            ease: shoulder * 0.8
        )
        // 主体：右上、右下、左下
        path.wikiRoundCorner(
            from: CGPoint(x: r.maxX - body * 1.2, y: bodyY),
            corner: CGPoint(x: r.maxX, y: bodyY),
            to: CGPoint(x: r.maxX, y: bodyY + body * 1.2)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: r.maxX, y: r.maxY - body * 1.2),
            corner: CGPoint(x: r.maxX, y: r.maxY),
            to: CGPoint(x: r.maxX - body * 1.2, y: r.maxY)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: r.minX + body * 1.2, y: r.maxY),
            corner: CGPoint(x: r.minX, y: r.maxY),
            to: CGPoint(x: r.minX, y: r.maxY - body * 1.2)
        )
        path.closeSubpath()
        return path
    }
}

// MARK: - Sheet with a folded corner

/// 一张纸：右上角折下来一个角；四个角是连续曲率圆角。
struct WikiSheetShape: InsettableShape {
    var fold: CGFloat = 26
    var corner: CGFloat = 20
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> WikiSheetShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let radius = min(corner, min(r.width, r.height) / 3)
        let f = min(fold, min(r.width, r.height) / 2)

        var path = Path()
        path.move(to: CGPoint(x: r.minX + radius * 1.2, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - f, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + f))
        path.wikiRoundCorner(
            from: CGPoint(x: r.maxX, y: r.maxY - radius * 1.2),
            corner: CGPoint(x: r.maxX, y: r.maxY),
            to: CGPoint(x: r.maxX - radius * 1.2, y: r.maxY)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: r.minX + radius * 1.2, y: r.maxY),
            corner: CGPoint(x: r.minX, y: r.maxY),
            to: CGPoint(x: r.minX, y: r.maxY - radius * 1.2)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: r.minX, y: r.minY + radius * 1.2),
            corner: CGPoint(x: r.minX, y: r.minY),
            to: CGPoint(x: r.minX + radius * 1.2, y: r.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// 折角翻下来的三角，放在纸页右上角。
/// 斜边与 `WikiSheetShape` 的切角完全重合；翻下来的那个尖角略微磨圆，纸不会有针尖。
struct WikiFoldFlapShape: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) * 0.14
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.wikiRoundCorner(
            from: CGPoint(x: rect.minX + k * 1.2, y: rect.maxY),
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            to: CGPoint(x: rect.minX, y: rect.maxY - k * 1.2)
        )
        path.closeSubpath()
        return path
    }
}

/// 一行手写的陶土色字迹：两个起伏，比单个弧线更像写字。
struct WikiWritingStroke: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addCurve(
            to: CGPoint(x: rect.minX + rect.width * 0.5, y: rect.midY - 0.4),
            control1: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.midY - 2.4),
            control2: CGPoint(x: rect.minX + rect.width * 0.34, y: rect.midY + 2.0)
        )
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.midY - 0.8),
            control1: CGPoint(x: rect.minX + rect.width * 0.64, y: rect.midY - 2.2),
            control2: CGPoint(x: rect.minX + rect.width * 0.84, y: rect.midY + 1.8)
        )
        return path
    }
}

// MARK: - Wax seal

/// 陶土色封蜡：边缘有一点不规则，中间压一枚对勾。
///
/// 材质：左上受光的径向渐变 + 外缘一圈亮边 + 压进去的内圈与对勾（上沿暗、下沿亮）。
/// 出现时（盖下去）往外荡开一圈很淡的压痕，尊重「减少动态效果」。
struct WikiSeal: View {
    var size: CGFloat = 20

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stamped = false

    var body: some View {
        ZStack {
            // 压痕：盖下去的那一下，往外荡开一圈就没了。
            Circle()
                .stroke(WikiStyle.accent.opacity(0.35), lineWidth: 1)
                .frame(width: size, height: size)
                .scaleEffect(stamped ? 2.1 : 1)
                .opacity(stamped ? 0 : 0.9)

            WikiSealShape()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.88, green: 0.52, blue: 0.38),
                            WikiStyle.accent,
                            Color(red: 0.68, green: 0.33, blue: 0.21),
                        ],
                        center: UnitPoint(x: 0.34, y: 0.28),
                        startRadius: 0,
                        endRadius: size * 0.82
                    )
                )
            // 外缘：下沿一线暗边，上沿一线亮边。
            WikiSealShape()
                .stroke(Color.black.opacity(0.14), lineWidth: 0.6)
                .padding(0.5)
            WikiSealShape()
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.38), Color.white.opacity(0)],
                        startPoint: .topLeading,
                        endPoint: .center
                    ),
                    lineWidth: 0.8
                )
                .padding(0.9)

            // 压进去的内圈：暗线偏上左、亮线偏下右。
            Circle()
                .stroke(Color.black.opacity(0.16), lineWidth: 0.6)
                .frame(width: size * 0.62, height: size * 0.62)
                .offset(x: -0.3, y: -0.3)
            Circle()
                .stroke(Color.white.opacity(0.30), lineWidth: 0.6)
                .frame(width: size * 0.62, height: size * 0.62)
                .offset(x: 0.3, y: 0.3)

            Image(systemName: "checkmark")
                .font(.system(size: size * 0.32, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.94))
                .shadow(color: Color.black.opacity(0.22), radius: 0, x: 0, y: -0.5)
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 0.8)
        .shadow(color: Color.black.opacity(0.10), radius: 3, x: 0, y: 2)
        .onAppear {
            if reduceMotion {
                stamped = true
            } else {
                withAnimation(.easeOut(duration: 0.55).delay(0.08)) { stamped = true }
            }
        }
        .accessibilityLabel(Text("已同步"))
    }
}

private struct WikiSealShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let lobes = 22

        // 两个频率叠起来的不规则边：蜡压开时不会是正圆；中点折线 + 二次曲线抹平成软边。
        let points: [CGPoint] = (0..<lobes).map { index in
            let t = Double(index)
            let angle = (t / Double(lobes)) * 2 * .pi - .pi / 2
            let wobble = 1 + 0.026 * sin(t * 2.7) + 0.016 * sin(t * 1.1 + 0.8)
            return CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius * CGFloat(wobble),
                y: center.y + CGFloat(sin(angle)) * radius * CGFloat(wobble)
            )
        }

        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }

        var path = Path()
        path.move(to: mid(points[lobes - 1], points[0]))
        for index in 0..<lobes {
            path.addQuadCurve(
                to: mid(points[index], points[(index + 1) % lobes]),
                control: points[index]
            )
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Empty vault illustration

/// 空库的插画：一只敞开的文件夹，里面夹着两张写过字的纸，前片压着一枚封蜡。
///
/// 入场时纸页从文件夹里升起来、字迹自己写完、封蜡盖下去；之后纸页缓慢呼吸。
struct WikiFolderIllustration: View {
    let scheme: ColorScheme
    var scale: CGFloat = 1

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false
    @State private var sealIn = false
    @State private var lineIn = false
    @State private var floating = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            backPanel
            papers
                .offset(y: entered ? 0 : 9)
            frontPanel
            frontHighlight
            if sealIn {
                WikiSeal(size: 22)
                    .offset(x: 230, y: 166)
                    .transition(.scale(scale: 1.6).combined(with: .opacity))
            }
            Text("wiki")
                .font(WikiStyle.mono(9, weight: .medium))
                .foregroundStyle(WikiStyle.secondary(scheme))
                // 压印字：下沿一线亮边，像压在纸里。
                .shadow(color: Color.white.opacity(scheme == .dark ? 0 : 0.6), radius: 0, x: 0, y: 0.6)
                .offset(x: 43, y: 15)
        }
        .frame(width: 300, height: 200)
        .scaleEffect(scale)
        .frame(width: 300 * scale, height: 200 * scale)
        .onAppear(perform: runEntrance)
        .accessibilityHidden(true)
    }

    private var papers: some View {
        ZStack(alignment: .topLeading) {
            // 后一张浮得少、前一张浮得多：两张纸有景深，呼吸不会是一块整体在动。
            noteSheet(width: 192, height: 150, rotation: 2.4, x: 74, y: 38, dogEar: false)
                .offset(y: floating ? -0.8 : 0)
            noteSheet(width: 200, height: 154, rotation: -2.0, x: 54, y: 32, dogEar: true)
                .offset(y: floating ? -1.8 : 0)
        }
    }

    private var backPanel: some View {
        WikiFolderSurface(
            shape: WikiFolderIllustrationBack(),
            scheme: scheme,
            bodyTop: 30,
            seed: 11,
            rimInset: 0.75
        )
        .overlay {
            WikiFolderIllustrationBack()
                .stroke(WikiStyle.inkLine(scheme), lineWidth: 1.5)
        }
        .frame(width: 300, height: 200)
    }

    private func noteSheet(
        width: CGFloat,
        height: CGFloat,
        rotation: Double,
        x: CGFloat,
        y: CGFloat,
        dogEar: Bool
    ) -> some View {
        let shape = dogEar
            ? AnyShape(WikiSheetShape(fold: 16, corner: 12))
            : AnyShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        let lineColor = WikiStyle.inkLine(scheme).opacity(0.45)

        return ZStack(alignment: .topLeading) {
            shape.fill(WikiStyle.card(scheme))
            // 纸往文件夹深处走，越靠下越暗一点（环境遮蔽）。
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0),
                        Color.black.opacity(scheme == .dark ? 0.20 : 0.055),
                    ],
                    startPoint: UnitPoint(x: 0.5, y: 0.5),
                    endPoint: .bottom
                )
            )
            shape.stroke(WikiStyle.inkLine(scheme).opacity(0.8), lineWidth: 1.2)

            VStack(alignment: .leading, spacing: 11) {
                Capsule()
                    .fill(WikiStyle.inkLine(scheme))
                    .frame(width: 84, height: 4)
                Capsule()
                    .fill(lineColor)
                    .frame(width: 120, height: 2)
                if dogEar {
                    // 写：干了的字迹 + 笔尖那一小段还是湿的（更深更粗），写完淡出。
                    let progress: CGFloat = lineIn ? 1 : 0
                    ZStack {
                        WikiWritingStroke()
                            .trim(from: 0, to: progress)
                            .stroke(
                                WikiStyle.accent.opacity(0.78),
                                style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
                            )
                        WikiWritingStroke()
                            .trim(from: max(0, progress - 0.07), to: progress)
                            .stroke(
                                WikiStyle.accent,
                                style: StrokeStyle(lineWidth: 2.9, lineCap: .round)
                            )
                            .opacity(Double(1 - progress))
                    }
                    .frame(width: 96, height: 7)
                } else {
                    Capsule()
                        .fill(lineColor)
                        .frame(width: 96, height: 2.5)
                }
                Capsule()
                    .fill(lineColor)
                    .frame(width: 104, height: 2)
                Capsule()
                    .fill(lineColor)
                    .frame(width: 76, height: 2)
            }
            .padding(18)
        }
        .frame(width: width, height: height)
        // 纸的厚度：下沿露出 1pt 纸边。
        .wikiPaperEdge(shape, scheme: scheme, depth: 1.2)
        .overlay(alignment: .topTrailing) {
            if dogEar {
                WikiFoldFlap(
                    scheme: scheme,
                    size: 16,
                    edge: WikiStyle.inkLine(scheme).opacity(0.7),
                    edgeWidth: 0.7
                )
            }
        }
        // 接触影（贴着纸）+ 环境影（纸与文件夹之间的空气）。
        .shadow(color: .black.opacity(scheme == .dark ? 0.30 : 0.07), radius: 1, x: 0, y: 0.8)
        .shadow(color: .black.opacity(scheme == .dark ? 0.26 : 0.05), radius: 5, x: 0, y: 2)
        .rotationEffect(.degrees(rotation))
        .offset(x: x, y: y)
    }

    private var frontPanel: some View {
        WikiFolderSurface(
            shape: WikiFolderIllustrationFront(),
            scheme: scheme,
            bodyTop: nil,
            seed: 23,
            lit: false,
            shadowed: false,
            front: true
        )
        .overlay {
            WikiFolderIllustrationFront()
                .stroke(WikiStyle.inkLine(scheme), lineWidth: 1.5)
        }
        .frame(width: 300, height: 100)
        .offset(y: 100)
        // 前片向上投影，压在纸上。
        .shadow(color: .black.opacity(scheme == .dark ? 0.32 : 0.07), radius: 6, x: 0, y: -2)
    }

    /// 前片上沿的一道受光，让纸片有厚度。
    private var frontHighlight: some View {
        WikiFolderIllustrationFront()
            .stroke(
                Color.white.opacity(scheme == .dark ? 0.16 : 0.55),
                lineWidth: 1
            )
            .frame(width: 300, height: 100)
            .offset(y: 100)
            .mask(alignment: .top) {
                Rectangle().frame(height: 24)
            }
    }

    private func runEntrance() {
        guard !reduceMotion else {
            entered = true
            sealIn = true
            lineIn = true
            return
        }
        withAnimation(.spring(response: 0.75, dampingFraction: 0.8)) {
            entered = true
        }
        withAnimation(.easeOut(duration: 0.9).delay(0.45)) {
            lineIn = true
        }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.6).delay(0.8)) {
            sealIn = true
        }
        withAnimation(
            .easeInOut(duration: 4.2).repeatForever(autoreverses: true).delay(1.3)
        ) {
            floating = true
        }
    }
}

/// 文件夹后片：圆角矩形 + 左上角标签页（两侧都是 S 形斜肩）。
private struct WikiFolderIllustrationBack: Shape {
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 16
        let tabTop: CGFloat = 10
        let tabLeft: CGFloat = 30
        let tabRight: CGFloat = 120
        let bodyTop = rect.minY + 30
        let lean: CGFloat = 8

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + radius * 1.2, y: bodyTop))
        // 左肩：上沿 → 爬上标签顶
        path.addLine(to: CGPoint(x: tabLeft - lean, y: bodyTop))
        path.wikiShoulder(to: CGPoint(x: tabLeft + lean, y: tabTop), ease: 7)
        // 标签顶 → 右肩落回上沿
        path.addLine(to: CGPoint(x: tabRight - lean, y: tabTop))
        path.wikiShoulder(to: CGPoint(x: tabRight + lean, y: bodyTop), ease: 7)
        // 主体
        path.wikiRoundCorner(
            from: CGPoint(x: rect.maxX - radius * 1.2, y: bodyTop),
            corner: CGPoint(x: rect.maxX, y: bodyTop),
            to: CGPoint(x: rect.maxX, y: bodyTop + radius * 1.2)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: rect.maxX, y: rect.maxY - radius * 1.2),
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            to: CGPoint(x: rect.maxX - radius * 1.2, y: rect.maxY)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: rect.minX + radius * 1.2, y: rect.maxY),
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            to: CGPoint(x: rect.minX, y: rect.maxY - radius * 1.2)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: rect.minX, y: bodyTop + radius * 1.2),
            corner: CGPoint(x: rect.minX, y: bodyTop),
            to: CGPoint(x: rect.minX + radius * 1.2, y: bodyTop)
        )
        path.closeSubpath()
        return path
    }
}

/// 文件夹前片：上沿是一条柔和的拱（中间平、两端略翘），下沿圆角与后片一致。
private struct WikiFolderIllustrationFront: Shape {
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 16
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + 10))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + 10),
            control1: CGPoint(x: rect.minX + rect.width * 0.24, y: rect.minY - 2),
            control2: CGPoint(x: rect.maxX - rect.width * 0.24, y: rect.minY - 2)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: rect.maxX, y: rect.maxY - radius * 1.2),
            corner: CGPoint(x: rect.maxX, y: rect.maxY),
            to: CGPoint(x: rect.maxX - radius * 1.2, y: rect.maxY)
        )
        path.wikiRoundCorner(
            from: CGPoint(x: rect.minX + radius * 1.2, y: rect.maxY),
            corner: CGPoint(x: rect.minX, y: rect.maxY),
            to: CGPoint(x: rect.minX, y: rect.maxY - radius * 1.2)
        )
        path.closeSubpath()
        return path
    }
}

#Preview("Folder") {
    ZStack {
        SettingsStyle.background(.light).ignoresSafeArea()
        WikiFolderIllustration(scheme: .light)
    }
}
