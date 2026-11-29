import SwiftUI

// 纸的材质层：颗粒、受光、凹槽阴影、折角。
// 只用 WikiStyle 现有 token（墨色 / 白 / 黑 的不同透明度），不引入新颜色、不引入依赖。
// 所有视图 accessibilityHidden、不响应点击，不改变任何布局尺寸。

// MARK: - Seeded noise

/// 固定种子的伪随机：同一张纸每次绘制的纹理都一样，滚动/重绘不会闪。
struct WikiSeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Grain

/// 纸纤维：细小的墨点 + 极少的短纤维。
/// 浅色 4% 左右、深色同量级，目的是「摸起来有纸味」，不是「看得见噪点」。
struct WikiPaperGrain: View {
    let scheme: ColorScheme
    var seed: UInt64 = 1
    /// 每多少平方点放一粒；越大越稀。
    var area: CGFloat = 70

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            var rng = WikiSeededGenerator(seed: seed)
            let ink = WikiStyle.ink(scheme)
            let dots = Int((size.width * size.height) / area)

            for _ in 0..<dots {
                let x = CGFloat.random(in: 0..<size.width, using: &rng)
                let y = CGFloat.random(in: 0..<size.height, using: &rng)
                let d = CGFloat.random(in: 0.5...1.1, using: &rng)
                let a = Double.random(in: 0.02...0.065, using: &rng)
                context.fill(
                    Path(ellipseIn: CGRect(x: x, y: y, width: d, height: d)),
                    with: .color(ink.opacity(scheme == .dark ? a * 0.8 : a))
                )
            }

            // 偶尔一根短纤维：3–6pt，略微弯曲。
            var fibres = Path()
            for _ in 0..<max(1, dots / 14) {
                let x = CGFloat.random(in: 0..<size.width, using: &rng)
                let y = CGFloat.random(in: 0..<size.height, using: &rng)
                let length = CGFloat.random(in: 3...6, using: &rng)
                let angle = CGFloat.random(in: -0.6...0.6, using: &rng)
                let end = CGPoint(x: x + cos(angle) * length, y: y + sin(angle) * length)
                fibres.move(to: CGPoint(x: x, y: y))
                fibres.addQuadCurve(
                    to: end,
                    control: CGPoint(x: (x + end.x) / 2, y: (y + end.y) / 2 - 0.8)
                )
            }
            context.stroke(
                fibres,
                with: .color(ink.opacity(scheme == .dark ? 0.035 : 0.04)),
                lineWidth: 0.4
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Folder surface

enum WikiFolderElevation {
    /// 放在桌面上。
    case rest
    /// 被选中：抬起一点点。
    case lifted
    /// 浮在遮罩之上（预览）。
    case floating
}

/// 文件夹纸面：渐变底 + 纸纹 + 上沿受光 + 下沿内阴影 + 凹槽阴影 + 接触/环境双层投影。
///
/// 光从左上来：上沿亮、下沿略沉；`bodyTop` 以下顶部有一小条阴影，
/// 让里面的索引卡看起来是「放在文件夹里」而不是「浮在上面」。
struct WikiFolderSurface<S: Shape>: View {
    let shape: S
    let scheme: ColorScheme
    var elevation: WikiFolderElevation = .rest
    /// 文件夹主体上沿（标签页下沿）的 y；传 nil 则不画凹槽阴影。
    var bodyTop: CGFloat? = 24
    var seed: UInt64 = 1
    /// 上沿受光线。调用处自己画了高光时关掉。
    var lit: Bool = true
    /// 受光线向内缩进（调用处有铅笔描边盖在边上时，让高光露在描边内侧）。
    var rimInset: CGFloat = 0
    /// 是否自带投影。前片这类「向上投影」的件自己管投影。
    var shadowed: Bool = true
    /// 前片：纸色上沿受光、向下渐深（后片是左上到右下）。
    var front: Bool = false
    /// 中性白纸面（首页领域卡/散页），不沿用文件夹的米色。
    var whitePaper: Bool = false

    var body: some View {
        let dark = scheme == .dark

        shape
            .fill(paperFill)
            .overlay {
                WikiPaperGrain(scheme: scheme, seed: seed)
                    .clipShape(shape)
            }
            .overlay {
                // 下沿内阴影：纸有一点点重量。
                shape.fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0), Color.black.opacity(dark ? 0.16 : 0.04)],
                        startPoint: UnitPoint(x: 0.5, y: 0.55),
                        endPoint: .bottom
                    )
                )
            }
            .overlay(alignment: .top) {
                // 凹槽：索引卡上方 10pt 的一道淡影。
                if let bodyTop {
                    LinearGradient(
                        colors: [Color.black.opacity(dark ? 0.22 : 0.055), Color.black.opacity(0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 10)
                    .frame(maxWidth: .infinity)
                    .offset(y: bodyTop)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .clipShape(shape)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                // 上沿受光：1pt 的白线，往下 35% 处消失。
                // 用 stroke + clip 取内侧一半，对非 InsettableShape 也成立。
                if lit {
                    shape
                        .stroke(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(dark ? 0.14 : 0.75), location: 0),
                                    .init(color: Color.white.opacity(0), location: 0.35),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 2 * (1 + rimInset)
                        )
                        .clipShape(shape)
                }
            }
            .shadow(
                color: Color.black.opacity(shadowed ? (dark ? 0.30 : 0.09) : 0),
                radius: 1.4,
                x: 0,
                y: 1
            )
            .shadow(
                color: Color.black.opacity(shadowed ? ambientOpacity(dark: dark) : 0),
                radius: ambientRadius,
                x: 0,
                y: ambientY
            )
    }

    private var paperFill: AnyShapeStyle {
        if whitePaper {
            return AnyShapeStyle(WikiStyle.paperGradient(scheme))
        }
        return AnyShapeStyle(
            front ? WikiStyle.folderFrontGradient(scheme) : WikiStyle.folderGradient(scheme)
        )
    }

    private var ambientRadius: CGFloat {
        switch elevation {
        case .rest: 12
        case .lifted: 18
        case .floating: 30
        }
    }

    private var ambientY: CGFloat {
        switch elevation {
        case .rest: 6
        case .lifted: 10
        case .floating: 16
        }
    }

    private func ambientOpacity(dark: Bool) -> Double {
        switch elevation {
        case .rest: dark ? 0.34 : 0.05
        case .lifted: dark ? 0.34 : 0.09
        case .floating: dark ? 0.42 : 0.18
        }
    }
}

// MARK: - Fold flap

/// 折角：翻下来的背面带一点对角受光，沿折线有一道细影落在纸上。
/// `WikiSheetShape(fold:)` 切掉的那个角，由它补上。
struct WikiFoldFlap: View {
    let scheme: ColorScheme
    var size: CGFloat = 26
    /// 折线、边线的颜色由调用处决定（插画用铅笔线，演示用发丝线）。
    var edge: Color
    var edgeWidth: CGFloat = 0.5

    var body: some View {
        WikiFoldFlapShape()
            .fill(WikiStyle.foldPaper(scheme))
            .overlay {
                // 背面：靠折线（右上）亮，远离折线（左下）略沉。
                WikiFoldFlapShape()
                    .fill(
                        LinearGradient(
                            colors: [Color.black.opacity(0), Color.black.opacity(scheme == .dark ? 0.18 : 0.045)],
                            startPoint: .topTrailing,
                            endPoint: .bottomLeading
                        )
                    )
            }
            .overlay {
                WikiFoldFlapShape()
                    .stroke(edge, lineWidth: edgeWidth)
            }
            .frame(width: size, height: size)
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.35 : 0.10),
                radius: 1.6,
                x: -0.8,
                y: 1.1
            )
    }
}

// MARK: - Paper thickness

extension View {
    /// 纸页厚度：纸下沿露出 1pt 的纸边（叠在后面，偏下 1pt）。
    func wikiPaperEdge<S: Shape>(_ shape: S, scheme: ColorScheme, depth: CGFloat = 1.2) -> some View {
        background {
            shape
                .fill(WikiStyle.hairline(scheme))
                .offset(y: depth)
        }
    }
}

// MARK: - Press-to-lift

private struct WikiCardPressedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 外层 `WikiFolderPressStyle` 告诉里面的纸：手指正按着。
    var wikiCardPressed: Bool {
        get { self[WikiCardPressedKey.self] }
        set { self[WikiCardPressedKey.self] = newValue }
    }
}

/// 文件夹卡的按压：整只文件夹只缩一点点（0.985），不降透明度；
/// 「抬起」交给里面的 `WikiIndexCardLift`，让手指按下时纸先被抽出来。
struct WikiFolderPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .environment(\.wikiCardPressed, configuration.isPressed)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// 文件夹里的那张索引卡：选中抬 3pt；按住再抬 2pt，并长出一层更软的影子；
/// 手指刚按下时一记很轻的触感。松手即触发原有点击（进预览），语义不变。
struct WikiIndexCardLift<Content: View>: View {
    let selected: Bool
    let scheme: ColorScheme
    private let content: Content

    @Environment(\.wikiCardPressed) private var pressed

    init(selected: Bool, scheme: ColorScheme, @ViewBuilder content: () -> Content) {
        self.selected = selected
        self.scheme = scheme
        self.content = content()
    }

    var body: some View {
        content
            .background {
                // 影子板：只在按住时有影，贴在索引卡正后方。
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(WikiStyle.card(scheme))
                    .shadow(
                        color: Color.black.opacity(pressed ? (scheme == .dark ? 0.30 : 0.08) : 0),
                        radius: 7,
                        x: 0,
                        y: 4
                    )
            }
            .offset(y: (selected ? -3 : 0) + (pressed ? -2 : 0))
            .animation(.spring(response: 0.28, dampingFraction: 0.75), value: pressed)
            .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.45), trigger: pressed) { _, new in new }
    }
}
