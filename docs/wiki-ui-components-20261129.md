# AA Wiki · 纸物件定稿参考包（2026-11-29，b1807）

> 状态：pp 真机确认「不用加了。就当前这版完美了。」这是定稿版源码，供后续 AI/工程师继续改时对照。
> 改的时候遵守：不改交互/信息结构/文案；只用 AA token；不引依赖；一屏同一种元素可见 ≤2；
> 独立白卡/表单卡 1 物理像素 `#D5D5D1`，透明位置卡 0.75pt 勾边 28 圆角，笔记纸卡 0.5 `#E6E6E6`；
> 禁止深色卡、彩色实心图标块、✨、手绘液态玻璃、玻璃内容卡、卡片内等宽、1pt 卡片描边。
> 位置卡：三行纯文字（label 13 上、值 15.5 下），行高 54、padding 18/8，无图标。

## Token 明细（与代码一致）

| 用途 | Light | Dark |
|---|---|---|
| 页面底 | #F9F9F7 | #151515 |
| 卡片/纸面 | #FFFFFF | #20201F |
| 墨色正文 | #131313 | #F9F9F7 |
| 次级文字 | black 58% | white 66% |
| 分区标题 | #7A7973 | white 44% |
| 发丝线 | #E6E6E6 | white 12% |
| 控件底 | #F0EFEC | white 8% |
| 三级文字 | #383835 | #C3C2B7 |
| 主按钮底 | #232323 | #F9F9F8 |
| 陶土 accent | #C6613F | 同 |
| 链接蓝 | #2F5FBF | #6E9BF5 |
| 同步绿 | #006300 | #91D68B |
| 琥珀 | #734500 | #FAB219 |
| 玫瑰 | #8E2626 | #F4ABAB |
| 卡片描边 | #D5D5D1 | #2A2A29 |
| 文件夹纸 | #F5EFE3 | white 7% |
| 文件夹深纸 | #EDE4D1 | white 11% |
| 折角背面 | #F6F4F0 | white 5% |

字阶：30/28 · 18 · 17/15 · 15.5 · 13.5 · 13 · 12 · 11.5 · 10.5/10 · mono 9–13.5（只给序号/计数）。

## 规范要点

- 材质层：`WikiPaperMaterial.swift`（纸纹、`WikiFolderSurface`、折角、按压抬起、笔尖）。
- 纸张层次：渐变 + 固定种子纸纹 + 上沿受光 + 下沿内阴影 + 标签下 10pt 凹槽影 + 接触/环境双层影。
- 动效：纸页升起、手写线 trim、封蜡压痕、盖章压纸 keyframe、纸页视差呼吸、笔尖逐字、目录逐行 25ms、模板卡按住/选中抬起。
- 键盘：`scrollDismissesKeyboard(.interactively)` + `@FocusState` + 点空白清焦点。


## `WikiStyle.swift`（完整源码）

```swift
import SwiftUI

/// Wiki 的视觉层：纸、墨、一条陶土色。
///
/// 颜色只来自 AA 现有 token：纸张底、白卡、墨色文字、发丝线，唯一的
/// accent 是 `AppTheme.claudeTerracotta`。不再用分类彩色块，质感来自
/// 纸纹、层叠阴影和动效。
enum WikiStyle {
    static func background(_ scheme: ColorScheme) -> Color { SettingsStyle.background(scheme) }
    static func card(_ scheme: ColorScheme) -> Color { SettingsStyle.card(scheme) }
    static func ink(_ scheme: ColorScheme) -> Color { SettingsStyle.ink(scheme) }
    static func secondary(_ scheme: ColorScheme) -> Color { SettingsStyle.secondary(scheme) }
    static func header(_ scheme: ColorScheme) -> Color { SettingsStyle.header(scheme) }
    static func hairline(_ scheme: ColorScheme) -> Color { SettingsStyle.hairline(scheme) }
    static func chip(_ scheme: ColorScheme) -> Color { AppTheme.composerControlFill(scheme) }
    static func text300(_ scheme: ColorScheme) -> Color { AppTheme.text300(scheme) }
    static func prominentFill(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentFill(scheme) }
    static func prominentLabel(_ scheme: ColorScheme) -> Color { AppTheme.sidebarProminentLabel(scheme) }

    static let accent = AppTheme.claudeTerracotta

    // 参考图里圈出的四种语义色：只用于文字、小图标和状态，不做大色块。
    static func blue(_ scheme: ColorScheme) -> Color { AppTheme.pickerCheckmark(scheme) }
    static func green(_ scheme: ColorScheme) -> Color { ConnectorStyle.successInk(scheme) }
    static func amber(_ scheme: ColorScheme) -> Color { ConnectorStyle.warningInk(scheme) }
    static func rose(_ scheme: ColorScheme) -> Color { ConnectorStyle.dangerInk(scheme) }

    static func accentSoft(_ scheme: ColorScheme) -> Color {
        accent.opacity(scheme == .dark ? 0.22 : 0.10)
    }

    static let cardRadius: CGFloat = SettingsStyle.cardRadius
    static let inset: CGFloat = SettingsStyle.inset

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        SettingsStyle.text(size, weight: weight)
    }

    /// 路径、序号、计数用等宽字体：它们本来就是文件系统里的字。
    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    /// 文件夹插画的纸色：比卡片底暖一点，和白色纸页分开。
    static func folderPaper(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.07)
            : Color(red: 0.961, green: 0.937, blue: 0.890)
    }

    /// 文件夹前片的深一号纸色。
    static func folderPaperDeep(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.11)
            : Color(red: 0.929, green: 0.894, blue: 0.820)
    }

    /// 纸页折角的背面。
    static func foldPaper(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.05)
            : Color(red: 0.965, green: 0.957, blue: 0.941)
    }

    /// 插画线条：比正文淡，像铅笔稿。
    static func inkLine(_ scheme: ColorScheme) -> Color {
        ink(scheme).opacity(scheme == .dark ? 0.5 : 0.32)
    }

    /// 文件夹后片的纸面：左上受光，右下略深。
    static func folderGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: [folderPaper(scheme), folderPaperDeep(scheme)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// 文件夹前片：上沿受光、向下略深。
    static func folderFrontGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: [folderPaper(scheme), folderPaperDeep(scheme)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 真实的卡片边框：和代码块同一条发丝线（#D5D5D1 / 1 物理像素）。
    static func cardBorder(_ scheme: ColorScheme) -> Color {
        ChatPalette.codeCardBorder.color
    }
}

// MARK: - Paper

/// 一张有纸纹的白卡：极淡的横线 + 双层阴影 + 发丝边。
struct WikiPaperCard: View {
    let scheme: ColorScheme
    var ruled: Bool = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
        shape
            .fill(WikiStyle.card(scheme))
            .overlay {
                if ruled {
                    WikiRuledPaper(scheme: scheme)
                        .clipShape(shape)
                }
            }
            .overlay {
                shape.strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            }
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.35 : 0.05),
                radius: 18,
                x: 0,
                y: 10
            )
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.18 : 0.03),
                radius: 1,
                x: 0,
                y: 1
            )
    }
}

/// 26pt 一行的极淡横线；用 Canvas 画，不增加视图层级。
private struct WikiRuledPaper: View {
    let scheme: ColorScheme

    var body: some View {
        Canvas { context, size in
            var path = Path()
            let spacing: CGFloat = 26
            var y = spacing
            while y < size.height {
                path.move(to: CGPoint(x: 16, y: y))
                path.addLine(to: CGPoint(x: size.width - 16, y: y))
                y += spacing
            }
            context.stroke(
                path,
                with: .color(WikiStyle.ink(scheme).opacity(0.035)),
                lineWidth: 0.5
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Folder tones

/// 只有一个色相：墨色图标 + 中性浅底。形状（tray/doc/person/link）
/// 负责区分，颜色不负责。
struct WikiFolderTone {
    let icon: String
    let color: Color
    let soft: Color
}

enum WikiFolderStyle {
    static func tone(folder: String, scheme: ColorScheme) -> WikiFolderTone {
        let name = folder.lowercased()
        if folder.contains("收件箱") || name == "raw" || name == "inbox" {
            return tone(icon: "tray", color: WikiStyle.amber(scheme), scheme: scheme)
        }
        if folder.contains("模板") || name == "templates" {
            return tone(icon: "square.on.square", color: WikiStyle.rose(scheme), scheme: scheme)
        }
        if folder.contains("关于我") || folder.contains("persona") {
            return tone(icon: "person.crop.circle", color: WikiStyle.green(scheme), scheme: scheme)
        }
        if folder.contains("随手") || folder.contains("fleeting") {
            return tone(icon: "pencil.line", color: WikiStyle.amber(scheme), scheme: scheme)
        }
        if folder.contains("附件") || name == "files" || name == "assets" {
            return tone(icon: "paperclip", color: WikiStyle.secondary(scheme), scheme: scheme)
        }
        return tone(icon: "doc.text", color: WikiStyle.blue(scheme), scheme: scheme)
    }

    static func tone(template: WikiTemplate, scheme: ColorScheme) -> WikiFolderTone {
        switch template {
        case .notes:
            return tone(icon: "doc.text", color: WikiStyle.blue(scheme), scheme: scheme)
        case .notesPersona:
            return tone(icon: "person.crop.circle", color: WikiStyle.green(scheme), scheme: scheme)
        case .knowledgeBase:
            return tone(icon: "books.vertical", color: WikiStyle.amber(scheme), scheme: scheme)
        case .empty:
            return tone(icon: "square.dashed", color: WikiStyle.secondary(scheme), scheme: scheme)
        }
    }

    private static func tone(
        icon: String,
        color: Color,
        scheme: ColorScheme
    ) -> WikiFolderTone {
        WikiFolderTone(icon: icon, color: color, soft: WikiStyle.chip(scheme))
    }
}

// MARK: - Icon tile

struct WikiIconTile: View {
    let tone: WikiFolderTone
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: tone.icon)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(tone.color)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(tone.soft)
            )
            .accessibilityHidden(true)
    }
}

```


## `WikiPaperMaterial.swift`（完整源码）

```swift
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

    var body: some View {
        let dark = scheme == .dark

        shape
            .fill(front ? WikiStyle.folderFrontGradient(scheme) : WikiStyle.folderGradient(scheme))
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

```


## `WikiIllustrations.swift`（完整源码）

```swift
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

```


## `WikiCreateFlowView.swift`（完整源码）

```swift
import SwiftUI
import UIKit

// 引导 + 创建：一条两步流。
//
// 视觉是「纸上的物件」：文件夹、折角纸页、封蜡。插画负责讲清楚 Wiki 是什么，
// 模板卡本身就是一只文件夹，笔记是一张写着字的纸。

// MARK: - Controls

struct WikiPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// 主操作：AA 的深色胶囊；不可用时退回浅色底，而不是一块灰。
struct WikiPrimaryButton: View {
    let title: String
    var loading: Bool = false
    var enabled: Bool = true
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button {
            guard enabled, !loading else { return }
            action()
        } label: {
            ZStack {
                Text(title)
                    .opacity(loading ? 0 : 1)
                if loading {
                    ProgressView()
                        .tint(WikiStyle.prominentLabel(scheme))
                }
            }
            .font(WikiStyle.font(17, weight: .medium))
            .foregroundStyle(enabled ? WikiStyle.prominentLabel(scheme) : WikiStyle.secondary(scheme))
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(.capsule)
            .background {
                Capsule()
                    .fill(enabled ? WikiStyle.prominentFill(scheme) : WikiStyle.chip(scheme))
            }
        }
        .buttonStyle(WikiPressStyle())
        .allowsHitTesting(enabled && !loading)
        .animation(.easeOut(duration: 0.2), value: enabled)
    }
}

/// 次要入口：官方那种蓝色下划线文字链接。
struct WikiLearnLink: View {
    var title: String = "了解 Wiki"
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.blue(scheme))
                .underline()
        }
        .buttonStyle(.plain)
        .frame(minHeight: 32)
        .accessibilityHint(title)
    }
}

// MARK: - Create flow

struct WikiCreateFlowView: View {
    private enum Stage: Equatable {
        case intro
        case setup
    }

    let model: WikiModel
    let connectors: [V2Connector]
    let canClose: Bool
    var onCreated: (WikiVault) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stage: Stage
    @State private var contentVisible = true
    @State private var template: WikiTemplate?
    @State private var previewTemplate: WikiTemplate?
    @State private var previewRowsVisible = false
    @Namespace private var templateNamespace
    private enum Field: Hashable {
        case root
        case name
    }

    @State private var connectorId: String?
    @FocusState private var focusedField: Field?
    @State private var name = ""
    @State private var root = "~/AgentsAnywhere/wiki"
    @State private var creating = false
    @State private var errorText: String?
    @State private var selectionTrigger = 0
    @State private var createdTrigger = 0
    @State private var appeared = false

    init(
        model: WikiModel,
        connectors: [V2Connector],
        startAtSetup: Bool = false,
        canClose: Bool = false,
        onCreated: @escaping (WikiVault) -> Void = { _ in }
    ) {
        self.model = model
        self.connectors = connectors
        self.canClose = canClose
        self.onCreated = onCreated
        _stage = State(initialValue: startAtSetup ? .setup : .intro)
        _connectorId = State(initialValue: connectors.first?.id)
    }

    var body: some View {
        ZStack {
            WikiStyle.background(scheme)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { focusedField = nil }

            VStack(spacing: 0) {
                if canClose || stage == .setup {
                    topBar
                }

                Group {
                    if stage == .intro {
                        intro
                    } else {
                        setup
                    }
                }
                .id(stage)
                .opacity(contentVisible && appeared ? 1 : 0)
                .offset(y: (contentVisible && appeared) || reduceMotion ? 0 : 10)
                .allowsHitTesting(!creating)

                footer
                    .opacity(appeared ? 1 : 0)
            }
            .padding(.top, 8)
            .padding(.bottom, 8)

            if let previewTemplate {
                templatePreviewOverlay(previewTemplate)
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .sensoryFeedback(.selection, trigger: selectionTrigger)
        .sensoryFeedback(.success, trigger: createdTrigger)
        .onAppear {
            if connectorId == nil { connectorId = connectors.first?.id }
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(.easeOut(duration: 0.45)) { appeared = true }
            }
        }
        .interactiveDismissDisabled(creating)
    }

    // MARK: Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            if stage == .setup {
                glassCircle(systemName: "chevron.left", label: "返回") {
                    go(.intro)
                }
            } else {
                Color.clear.frame(width: 44, height: 44)
            }

            Spacer(minLength: 8)

            if canClose {
                glassCircle(systemName: "xmark", label: "关闭") {
                    dismiss()
                }
                .allowsHitTesting(!creating)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, WikiStyle.inset)
        .frame(height: 52)
    }

    private func glassCircle(
        systemName: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WikiStyle.ink(scheme))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(WikiPressStyle())
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            progress

            if stage == .setup, let errorText {
                Text(errorText)
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            WikiPrimaryButton(
                title: stage == .intro ? "开始创建" : "创建",
                loading: creating,
                enabled: stage == .intro || canCreate,
                action: primaryAction
            )

            if stage == .intro {
                WikiLearnLink(title: "已有库？选一个文件夹") {
                    template = .empty
                    go(.setup)
                }
            } else {
                Text("建好后，Agent 就能读写这个库。")
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.top, 10)
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(0..<2, id: \.self) { index in
                Capsule()
                    .fill(index <= stageIndex ? WikiStyle.accent : WikiStyle.ink(scheme).opacity(0.12))
                    .frame(width: 28, height: 3)
            }
        }
        .animation(.easeOut(duration: 0.25), value: stage)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(stageIndex + 1) 步，共 2 步")
    }

    private var stageIndex: Int {
        stage == .intro ? 0 : 1
    }

    // MARK: Stage 1

    private var intro: some View {
        ViewThatFits(in: .vertical) {
            spaciousIntro
            ScrollView { compactIntro }
        }
    }

    private var spaciousIntro: some View {
        VStack(spacing: 0) {
            introHeader
            Spacer(minLength: 16)
            WikiOnboardingDemo()
            Spacer(minLength: 16)
        }
    }

    private var compactIntro: some View {
        VStack(spacing: 0) {
            introHeader
            WikiOnboardingDemo()
                .padding(.top, 22)
        }
    }

    private var introHeader: some View {
        VStack(spacing: 9) {
            Text("你的 Wiki")
                .font(WikiStyle.font(30, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(WikiStyle.ink(scheme))
            Text("把想法、读到的话和走过的路，都放进来。\nAgent 和你写同一本。")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    // MARK: Stage 2

    private var setup: some View {
        VStack(spacing: 0) {
            Text("创建 Wiki")
                .font(WikiStyle.font(28, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(WikiStyle.ink(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    templateSection
                    locationSection
                }
                .padding(.top, 18)
                .padding(.bottom, 12)
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { focusedField = nil }
                }
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.header(scheme))
            .padding(.horizontal, 16)
    }

    private var templateSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("模板")

            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(WikiTemplate.allCases) { option in
                        templateCard(option)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, WikiStyle.inset, for: .scrollContent)
            .contentMargins(.vertical, 10, for: .scrollContent)
            .frame(height: 230)

            Text("左右滑动 · 点卡片看目录")
                .font(WikiStyle.font(12))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .padding(.horizontal, 16)
        }
    }

    private func templateCard(_ option: WikiTemplate) -> some View {
        let selected = template == option
        let tone = WikiFolderStyle.tone(template: option, scheme: scheme).color
        let shape = WikiFolderShape()
        let index = (WikiTemplate.allCases.firstIndex(of: option) ?? 0) + 1

        return Button {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                previewTemplate = option
            }
            selectionTrigger += 1
        } label: {
            // 选中抬 3pt；按住再抬 2pt（纸被「抽出来」一点），松手才进预览。
            WikiIndexCardLift(selected: selected, scheme: scheme) {
                cardIndexSheet(option, selected: selected)
            }
                .padding(EdgeInsets(top: 33, leading: 9, bottom: 9, trailing: 9))
                .frame(width: 228, height: 208, alignment: .topLeading)
                .background(alignment: .topLeading) {
                    WikiFolderSurface(
                        shape: shape,
                        scheme: scheme,
                        elevation: selected ? .lifted : .rest,
                        bodyTop: 24,
                        seed: UInt64(index)
                    )
                }
                .overlay(alignment: .topLeading) {
                    Text(String(format: "%02d", index))
                        .font(WikiStyle.mono(10.5, weight: .semibold))
                        .foregroundStyle(tone)
                        .padding(.leading, 16)
                        .frame(height: 24, alignment: .center)
                }
                .overlay {
                    shape.strokeBorder(
                        selected ? WikiStyle.accent : WikiStyle.cardBorder(scheme),
                        lineWidth: selected ? 1.5 : 1 / UIScreen.main.scale
                    )
                }
                .contentShape(shape)
        }
        .buttonStyle(WikiFolderPressStyle())
        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
            content
                .scaleEffect(phase.isIdentity ? 1 : 0.95)
                .opacity(phase.isIdentity ? 1 : 0.6)
                .rotation3DEffect(
                    .degrees(phase.value * -5),
                    axis: (x: 0, y: 1, z: 0),
                    perspective: 0.55
                )
        }
        .opacity(previewTemplate == option ? 0 : 1)
        .matchedGeometryEffect(
            id: option.rawValue,
            in: templateNamespace,
            isSource: previewTemplate == nil
        )
        .animation(.spring(response: 0.38, dampingFraction: 0.78), value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// 文件夹里那张白色索引卡：内容都写在纸上，而不是直接浮在卡片上。
    private func cardIndexSheet(_ option: WikiTemplate, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(option.structure)
                .font(WikiStyle.font(15, weight: .semibold))
                .foregroundStyle(WikiStyle.ink(scheme))
                .lineSpacing(2)
                .lineLimit(1)
                .minimumScaleFactor(0.9)

            Text(option.detail)
                .font(WikiStyle.font(11.5))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .lineSpacing(2)
                .lineLimit(2)
                .padding(.top, 4)

            folderPreview(option)
                .padding(.top, 8)

            Spacer(minLength: 6)

            footerRow(option, selected: selected)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1 / UIScreen.main.scale)
                }
                // 接触影：卡贴着文件夹底；选中抬起后，影子拉长变软。
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.30 : 0.07),
                    radius: selected ? 1.5 : 1,
                    x: 0,
                    y: selected ? 1.5 : 0.8
                )
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.26 : (selected ? 0.10 : 0.045)),
                    radius: selected ? 7 : 3,
                    x: 0,
                    y: selected ? 4 : 1.5
                )
        }
    }

    private func folderPreview(_ option: WikiTemplate) -> some View {
        Group {
            if option.highlightFolders.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "square.dashed")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                    Text("空目录")
                        .font(WikiStyle.font(11.5))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10, alignment: .leading),
                        GridItem(.flexible(), spacing: 10, alignment: .leading),
                    ],
                    alignment: .leading,
                    spacing: 4
                ) {
                    ForEach(option.highlightFolders, id: \.self) { folder in
                        HStack(spacing: 5) {
                            Image(systemName: "folder")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                            Text(folder)
                                .font(WikiStyle.font(11.5))
                                .foregroundStyle(WikiStyle.secondary(scheme))
                                .lineLimit(1)
                        }
                        .frame(height: 20, alignment: .leading)
                    }
                }
            }
        }
        .frame(height: 44, alignment: .topLeading)
    }

    private func footerRow(_ option: WikiTemplate, selected: Bool) -> some View {
        VStack(spacing: 7) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
            HStack(spacing: 8) {
                Text(countLabel(option))
                    .font(WikiStyle.mono(9.5))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.85))
                Spacer(minLength: 0)
                if selected {
                    ZStack {
                        Circle().fill(WikiStyle.accent)
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 15, height: 15)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .frame(height: 15)
        }
    }

    private func countLabel(_ option: WikiTemplate) -> String {
        let folders = option.folders.isEmpty ? "空目录" : "\(option.folders.count) 个文件夹"
        return "\(folders) · \(option.files.count) 个文件"
    }

    // MARK: Template preview

    private func templatePreviewOverlay(_ option: WikiTemplate) -> some View {
        ZStack {
            Color.black
                .opacity(scheme == .dark ? 0.52 : 0.30)
                .ignoresSafeArea()
                .onTapGesture { closePreview() }

            templatePreviewCard(option)
                .matchedGeometryEffect(
                    id: option.rawValue,
                    in: templateNamespace,
                    isSource: previewTemplate != nil
                )
                .padding(.horizontal, 20)
                .onAppear {
                    previewRowsVisible = false
                    if reduceMotion {
                        previewRowsVisible = true
                    } else {
                        withAnimation(.easeOut(duration: 0.35).delay(0.12)) {
                            previewRowsVisible = true
                        }
                    }
                }
        }
    }

    private func templatePreviewCard(_ option: WikiTemplate) -> some View {
        let tone = WikiFolderStyle.tone(template: option, scheme: scheme).color
        let shape = WikiFolderShape(tabWidth: 96, tabHeight: 26, corner: 22)
        let index = (WikiTemplate.allCases.firstIndex(of: option) ?? 0) + 1

        return previewSheet(option)
            .padding(EdgeInsets(top: 36, leading: 10, bottom: 10, trailing: 10))
            .frame(width: 336)
            .background(alignment: .topLeading) {
                WikiFolderSurface(
                    shape: shape,
                    scheme: scheme,
                    elevation: .floating,
                    bodyTop: 26,
                    seed: UInt64(index)
                )
            }
            .overlay(alignment: .topLeading) {
                Text(String(format: "%02d", index))
                    .font(WikiStyle.mono(10.5, weight: .semibold))
                    .foregroundStyle(tone)
                    .padding(.leading, 18)
                    .frame(height: 26, alignment: .center)
            }
            .overlay {
                shape.strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1 / UIScreen.main.scale)
            }
    }

    /// 预览也是「文件夹 + 里面一张纸」：纸上是完整目录和确认按钮。
    private func previewSheet(_ option: WikiTemplate) -> some View {
        let rows = previewRows(option)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(option.structure)
                        .font(WikiStyle.font(17, weight: .semibold))
                        .foregroundStyle(WikiStyle.ink(scheme))
                    Text(option.detail)
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .lineSpacing(2)
                }
                Spacer(minLength: 8)
                Button {
                    closePreview()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(WikiStyle.chip(scheme)))
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.top, 14)

            HStack(spacing: 8) {
                Text("目录")
                    .font(WikiStyle.font(12, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text(countLabel(option))
                    .font(WikiStyle.mono(9.5))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
            .padding(.top, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text("不会生成任何文件")
                            .font(WikiStyle.font(13))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                            .padding(.vertical, 12)
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            previewRow(row)
                                // 纸从文件夹里往上露出来：起点 9pt，前 8 行错开 25ms，
                                // 后面的行跟第 8 行一起出现（总等待 ≤ 0.2s）。
                                .opacity(previewRowsVisible ? 1 : 0)
                                .offset(y: previewRowsVisible || reduceMotion ? 0 : 9)
                                .animation(
                                    reduceMotion
                                        ? nil
                                        : .spring(response: 0.38, dampingFraction: 0.86)
                                            .delay(Double(min(index, 8)) * 0.025),
                                    value: previewRowsVisible
                                )
                        }
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxHeight: 240)
            .scrollIndicators(.hidden)

            Button {
                choosePreview(option)
            } label: {
                Text("使用这个模板")
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.prominentLabel(scheme))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(.capsule)
                    .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
            }
            .buttonStyle(WikiPressStyle())
            .padding(.top, 14)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1 / UIScreen.main.scale)
                }
        }
    }

    private struct PreviewRow {
        let name: String
        let depth: Int
        let isFolder: Bool
        let fileCount: Int
    }

    private func previewRows(_ option: WikiTemplate) -> [PreviewRow] {
        var rows: [PreviewRow] = []
        var seen = Set<String>()

        for folder in option.folders {
            let parts = folder.split(separator: "/")
            var path = ""
            for (depth, part) in parts.enumerated() {
                path = path.isEmpty ? String(part) : path + "/" + part
                guard seen.insert(path).inserted else { continue }
                let count = option.files.filter { $0.path.hasPrefix(path + "/") }.count
                rows.append(
                    PreviewRow(
                        name: String(part),
                        depth: depth,
                        isFolder: true,
                        fileCount: count
                    )
                )
            }
        }

        let rootFiles = option.files
            .map(\.path)
            .filter { !$0.contains("/") }
            .sorted()
        for file in rootFiles {
            rows.append(PreviewRow(name: file, depth: 0, isFolder: false, fileCount: 0))
        }
        return rows
    }

    private func previewRow(_ row: PreviewRow) -> some View {
        HStack(spacing: 8) {
            Image(systemName: row.isFolder ? "folder" : "doc.text")
                .font(.system(size: row.isFolder ? 11 : 10, weight: .regular))
                .foregroundStyle(
                    row.isFolder
                        ? WikiStyle.ink(scheme).opacity(0.6)
                        : WikiStyle.secondary(scheme).opacity(0.7)
                )
                .frame(width: 15)
            Text(row.name)
                .font(WikiStyle.font(row.isFolder ? 13 : 12.5, weight: row.isFolder ? .medium : .regular))
                .foregroundStyle(row.isFolder ? WikiStyle.ink(scheme) : WikiStyle.secondary(scheme))
                .lineLimit(1)
            Spacer(minLength: 6)
            if row.isFolder, row.fileCount > 0 {
                Text("\(row.fileCount)")
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
            }
        }
        .padding(.leading, CGFloat(row.depth) * 16)
        .frame(height: 30)
    }

    private func choosePreview(_ option: WikiTemplate) {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
            template = option
            previewTemplate = nil
        }
        previewRowsVisible = false
        selectionTrigger += 1
    }

    private func closePreview() {
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            previewTemplate = nil
        }
        previewRowsVisible = false
        selectionTrigger += 1
    }

    // MARK: Location

    private var locationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("位置")
            locationCard
                .padding(.horizontal, WikiStyle.inset)
        }
    }

    /// 位置卡：透明底，一条发丝线勾边；纯文字三行，不用图标、不用等宽。
    private var locationCard: some View {
        VStack(spacing: 0) {
            deviceRow
            hairline
            locationRow("文件夹") {
                TextField("~/AgentsAnywhere/wiki", text: $root)
                    .font(WikiStyle.font(15.5))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .root)
            }
            hairline
            locationRow("名称") {
                TextField("我的 Wiki", text: $name)
                    .font(WikiStyle.font(15.5))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .focused($focusedField, equals: .name)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 0.75)
        }
    }

    private var deviceRow: some View {
        Menu {
            ForEach(connectors) { connector in
                Button {
                    connectorId = connector.id
                    selectionTrigger += 1
                } label: {
                    if connectorId == connector.id {
                        Label(connector.name, systemImage: "checkmark")
                    } else {
                        Text(connector.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("设备")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.header(scheme))
                    HStack(spacing: 6) {
                        Circle()
                            .fill(
                                deviceOnline
                                    ? WikiStyle.green(scheme)
                                    : WikiStyle.secondary(scheme).opacity(0.45)
                            )
                            .frame(width: 5, height: 5)
                        Text(connectorName ?? "选择设备")
                            .font(WikiStyle.font(15.5))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(minHeight: 54)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func locationRow<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.header(scheme))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(minHeight: 54)
    }

    private var hairline: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(height: 0.5)
            .padding(.leading, 18)
    }

    private var connectorName: String? {
        connectors.first { $0.id == connectorId }?.name
    }

    private var deviceOnline: Bool {
        connectors.first { $0.id == connectorId }?.status == .online
    }

    private var canCreate: Bool {
        template != nil && connectorId != nil
    }

    // MARK: Actions

    private func primaryAction() {
        switch stage {
        case .intro:
            go(.setup)
        case .setup:
            Task { await create() }
        }
    }

    private func go(_ next: Stage) {
        guard stage != next, contentVisible, !creating else { return }
        selectionTrigger += 1

        if reduceMotion {
            stage = next
            contentVisible = true
            return
        }

        withAnimation(.easeOut(duration: 0.18)) { contentVisible = false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { stage = next }
            withAnimation(.easeOut(duration: 0.3)) { contentVisible = true }
        }
    }

    private func create() async {
        guard let template, let connectorId, !creating else { return }
        creating = true
        errorText = nil
        let vault = await model.addVault(
            connectorId: connectorId,
            name: name,
            root: root,
            template: template
        )
        creating = false
        if let vault {
            createdTrigger += 1
            onCreated(vault)
        } else {
            errorText = model.errorMessage
        }
    }
}

// MARK: - Demo

/// 引导里的实物演示：一只文件夹托着一张纸，纸上有你写的一句、Agent 接的一句。
/// 「我写 / Agent 写」切换时，光标和封蜡就是状态本身。
private struct WikiOnboardingDemo: View {
    private enum Writer: Equatable {
        case me
        case agent
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var chipNamespace
    @State private var writer: Writer = .me
    @State private var typed = ""
    @State private var showsLink = false
    @State private var showsSync = false
    @State private var showsHint = true
    @State private var typingTask: Task<Void, Never>?
    @State private var syncPulse = 0

    private let notePath = "笔记 / 阅读"
    private let mineLine = "海边的卡夫卡"
    private let bodyLine = "下午的光很好，读完了第 12 章。"
    private let agentLine = "记下了，也连到了「读书笔记」"
    private let noteTags = ["#村上春树", "#夏天"]
    private let noteLink = "[[读书笔记]]"

    private let sheetWidth: CGFloat = 264
    private let sheetHeight: CGFloat = 174
    private let sheetOffset: CGFloat = 48

    var body: some View {
        VStack(spacing: 16) {
            illustration
            chipBar
            Text("点「Agent 写」看看")
                .font(WikiStyle.font(12))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .opacity(showsHint ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: showsHint)
        }
        .sensoryFeedback(.selection, trigger: writer)
        .sensoryFeedback(.success, trigger: syncPulse)
        .onDisappear { typingTask?.cancel() }
    }

    // MARK: Scene

    private var illustration: some View {
        ZStack(alignment: .topLeading) {
            folderBack
            noteSheet
                // 封蜡落下的一瞬，纸被压下去 0.8pt 再弹回来。
                .keyframeAnimator(initialValue: CGFloat(0), trigger: syncPulse) { view, dy in
                    view.offset(y: reduceMotion ? 0 : dy)
                } keyframes: { _ in
                    CubicKeyframe(0.8, duration: 0.07)
                    SpringKeyframe(0, duration: 0.45, spring: Spring(duration: 0.35, bounce: 0.45))
                }
                .offset(y: sheetOffset)
        }
        .frame(width: 280, height: sheetOffset + sheetHeight, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("示例笔记：你写下「海边的卡夫卡」，Agent 补充「记下了，也连到了读书笔记」，纸上盖一枚已同步的封蜡。")
    }

    private var folderBack: some View {
        let shape = WikiFolderShape()
        return WikiFolderSurface(
            shape: shape,
            scheme: scheme,
            bodyTop: 24,
            seed: 5,
            rimInset: 0.75
        )
            .overlay {
                shape.stroke(WikiStyle.inkLine(scheme), lineWidth: 1.5)
            }
            .overlay(alignment: .topLeading) {
                Text("wiki")
                    .font(WikiStyle.mono(9, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    // 压印字：下沿一线亮边。
                    .shadow(color: Color.white.opacity(scheme == .dark ? 0 : 0.6), radius: 0, x: 0, y: 0.6)
                    .padding(.leading, 15)
                    .frame(height: 24)
            }
            .frame(width: 264, height: 178)
            .offset(x: 16)
    }

    private var noteSheet: some View {
        let shape = WikiSheetShape(fold: 26, corner: 20)
        return VStack(alignment: .leading, spacing: 0) {
            Text(notePath)
                .font(WikiStyle.mono(9.5))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.85))
                .lineLimit(1)

            Text(mineLine)
                .font(WikiStyle.font(18, weight: .semibold))
                .foregroundStyle(WikiStyle.ink(scheme))
                .padding(.top, 14)

            HStack(spacing: 4) {
                Text(bodyLine)
                    .font(WikiStyle.font(12.5))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                if writer == .me, !reduceMotion {
                    WikiCaret(color: WikiStyle.ink(scheme).opacity(0.55))
                        .padding(.top, 1)
                }
            }
            .padding(.top, 6)

            agentBlock
                .padding(.top, 14)

            Spacer(minLength: 10)

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.bottom, 8)

            footer
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 15)
        .frame(width: sheetWidth, height: sheetHeight, alignment: .topLeading)
        .background {
            shape.fill(WikiStyle.card(scheme))
                // 纸的厚度：下沿露出 1.2pt 纸边。
                .wikiPaperEdge(shape, scheme: scheme, depth: 1.2)
                // 接触影（纸压在文件夹上）+ 环境影（纸与桌面之间）。
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.34 : 0.08),
                    radius: 1.2,
                    x: 0,
                    y: 1
                )
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.40 : 0.07),
                    radius: 16,
                    x: 0,
                    y: 8
                )
        }
        .overlay {
            shape.strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
        }
        .overlay(alignment: .topTrailing) {
            WikiFoldFlap(
                scheme: scheme,
                size: 26,
                edge: WikiStyle.hairline(scheme)
            )
        }
        .overlay(alignment: .topTrailing) {
            if showsSync {
                WikiSeal(size: 18)
                    .offset(x: -8, y: 8)
                    .transition(.scale(scale: 1.55).combined(with: .opacity))
            }
        }
    }

    @ViewBuilder private var agentBlock: some View {
        HStack(alignment: .top, spacing: 9) {
            if writer == .agent || !typed.isEmpty {
                Capsule()
                    .fill(WikiStyle.accent.opacity(0.5))
                    .frame(width: 2, height: 16)
                    .padding(.top, 1)
            }

            VStack(alignment: .leading, spacing: 0) {
                if typed.isEmpty {
                    Text("Agent 会接着写在这里…")
                        .font(WikiStyle.font(12.5))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.62))
                } else {
                    HStack(spacing: 4) {
                        Text(typed)
                            .font(WikiStyle.font(13.5))
                            .foregroundStyle(WikiStyle.accent)
                            .overlay(alignment: .bottomTrailing) {
                                // 笔尖跟在字尾：每写一个字轻点一下，写完收进纸里（再盖封蜡）。
                                // 放在 overlay 里，不占宽度，不会让这行折行。
                                if writer == .agent && !showsSync && !reduceMotion {
                                    WikiPenNib(tick: typed.count)
                                        .offset(x: 6, y: 2)
                                        .transition(
                                            .scale(scale: 0.2, anchor: .bottomLeading)
                                                .combined(with: .opacity)
                                        )
                                }
                            }
                    }
                }
            }
        }
        .frame(minHeight: 19, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            ForEach(noteTags, id: \.self) { tag in
                Text(tag)
            }
            Spacer(minLength: 6)
            if showsLink {
                Text(noteLink)
                    .foregroundStyle(WikiStyle.blue(scheme))
                    .transition(.opacity)
            }
            statusView
        }
        .font(WikiStyle.font(10, weight: .medium))
        .foregroundStyle(WikiStyle.secondary(scheme))
    }

    @ViewBuilder private var statusView: some View {
        if showsSync {
            Text("已同步")
                .foregroundStyle(WikiStyle.green(scheme))
                .transition(.opacity)
        } else if writer == .agent && !typed.isEmpty {
            HStack(spacing: 3) {
                Circle()
                    .fill(WikiStyle.blue(scheme))
                    .frame(width: 4, height: 4)
                Text("正在写…")
            }
            .foregroundStyle(WikiStyle.blue(scheme))
            .transition(.opacity)
        } else {
            Text("草稿")
        }
    }

    // MARK: Chips

    private var chipBar: some View {
        HStack(spacing: 4) {
            chipButton("我写", value: .me)
            chipButton("Agent 写", value: .agent)
        }
        .padding(3)
        .background(Capsule().fill(WikiStyle.chip(scheme)))
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: writer)
    }

    private func chipButton(_ title: String, value: Writer) -> some View {
        Button {
            choose(value)
        } label: {
            Text(title)
                .font(WikiStyle.font(13, weight: .medium))
                .foregroundStyle(
                    writer == value ? WikiStyle.prominentLabel(scheme) : WikiStyle.text300(scheme)
                )
                .padding(.horizontal, 16)
                .frame(minHeight: 32)
                .background {
                    if writer == value {
                        Capsule()
                            .fill(WikiStyle.prominentFill(scheme))
                            .matchedGeometryEffect(id: "writerPill", in: chipNamespace)
                    }
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .accessibilityAddTraits(writer == value ? .isSelected : [])
    }

    private func choose(_ next: Writer) {
        guard next != writer else { return }
        showsHint = false
        typingTask?.cancel()

        if next == .agent {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                writer = .agent
            }
            withAnimation(.easeOut(duration: 0.2)) {
                showsLink = false
                showsSync = false
            }
            runAgent()
        } else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                writer = .me
            }
            withAnimation(.easeOut(duration: 0.2)) {
                typed = ""
                showsLink = false
                showsSync = false
            }
        }
    }

    private func runAgent() {
        if reduceMotion {
            typed = agentLine
            showsLink = true
            showsSync = true
            syncPulse += 1
            return
        }

        typed = ""
        typingTask = Task { @MainActor in
            for character in agentLine {
                try? await Task.sleep(for: .milliseconds(65))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.08)) {
                    typed.append(character)
                }
            }

            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                showsLink = true
            }

            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }

            withAnimation(.spring(response: 0.32, dampingFraction: 0.55)) {
                showsSync = true
            }
            syncPulse += 1
        }
    }
}

/// 笔尖：钢笔尖朝左下，每多写一个字就轻轻点一下纸。
private struct WikiPenNib: View {
    /// 已写字数；变化一次点一下。
    let tick: Int

    var body: some View {
        let down = tick.isMultiple(of: 2)
        WikiPenNibShape()
            .fill(WikiStyle.accent)
            .overlay {
                // 笔尖中缝。
                Capsule()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 0.6, height: 5)
                    .offset(y: 1.5)
            }
            .frame(width: 7, height: 11)
            .rotationEffect(.degrees(down ? 26 : 31), anchor: .bottom)
            .offset(y: down ? 0 : -1.6)
            .animation(.spring(response: 0.14, dampingFraction: 0.55), value: tick)
            .accessibilityHidden(true)
    }
}

private struct WikiPenNibShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + w * 0.5, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.45))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.18, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.82, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + h * 0.45))
        path.closeSubpath()
        return path
    }
}

/// 写字的插入光标：两像素宽的竖线，缓慢呼吸。
private struct WikiCaret: View {
    let color: Color
    @State private var on = false

    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(color)
            .frame(width: 2, height: 16)
            .opacity(on ? 1 : 0.15)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    on = true
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Empty state

/// 还没有库：一只装着纸的文件夹当主视觉，下面用编号卡说明它是怎么工作的。
struct WikiEmptyStateView: View {
    var onCreate: () -> Void
    var onLearn: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            spaciousContent
            ScrollView { compactContent }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                withAnimation(.easeOut(duration: 0.5)) { appeared = true }
            }
        }
    }

    private var spaciousContent: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            illustration
            Spacer(minLength: 14)
            titleBlock
            Spacer(minLength: 14)
            stepsCard
            Spacer(minLength: 14)
            actions
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 20)
    }

    private var compactContent: some View {
        VStack(spacing: 22) {
            illustration
            titleBlock
            stepsCard
            actions
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 24)
    }

    private var illustration: some View {
        WikiFolderIllustration(scheme: scheme, scale: 0.7)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 10)
            .scaleEffect(appeared ? 1 : 0.98)
            .animation(.easeOut(duration: 0.5), value: appeared)
    }

    private var titleBlock: some View {
        VStack(spacing: 9) {
            Text("还没有 Wiki")
                .font(WikiStyle.font(30, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(WikiStyle.ink(scheme))
            Text("把想法、读到的话和走过的路，放进一个文件夹。\nAgent 也读，也能接着写。")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .multilineTextAlignment(.center)
                .lineSpacing(4)
        }
        .frame(maxWidth: .infinity)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 10)
        .animation(.easeOut(duration: 0.45).delay(0.06), value: appeared)
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepRow("1", title: "建一个库", detail: "选一个文件夹，挑个模板")
            stepRow("2", title: "和 Agent 一起写", detail: "在对话里说「记到 Wiki」")
            stepRow("3", title: "文件留在你的机器上", detail: "纯 markdown，随时带走")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .shadow(color: AppTheme.controlShadow(scheme), radius: 14, x: 0, y: 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1 / UIScreen.main.scale)
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 8)
        .animation(.easeOut(duration: 0.4).delay(0.1), value: appeared)
    }

    private func stepRow(_ number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(number)
                .font(WikiStyle.mono(12, weight: .medium))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .frame(width: 9, alignment: .leading)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                Text(detail)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .lineSpacing(2)
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            WikiPrimaryButton(title: "创建 Wiki", action: onCreate)
            WikiLearnLink(action: onLearn)
        }
        .opacity(appeared ? 1 : 0)
        .animation(.easeOut(duration: 0.4).delay(0.18), value: appeared)
    }
}

#Preview("Empty") {
    WikiEmptyStateView(onCreate: {}, onLearn: {})
}

```


## `WikiTemplates.swift`（完整源码）

```swift
import Foundation

/// The four scaffolds offered when a vault is created.
///
/// The picker shows `structure` and `detail` only — templates have no names in
/// the UI. Content is written by the connector, deterministically, before the
/// app leaves the creation sheet.
nonisolated enum WikiTemplate: String, CaseIterable, Identifiable, Sendable {
    case notes
    case notesPersona
    case knowledgeBase
    case empty

    var id: String { rawValue }

    /// The one-line folder preview on the picker card.
    var structure: String {
        switch self {
        case .notes: return "收件箱 / 笔记 / 附件"
        case .notesPersona: return "收件箱 / 笔记 / 附件 / 关于我"
        case .knowledgeBase: return "raw / 三类笔记 / Index / Log"
        case .empty: return "空库 / 已有文件夹"
        }
    }

    var detail: String {
        switch self {
        case .notes: return "附使用说明和三份笔记模板"
        case .notesPersona: return "你的自我档案：性格、价值观、表达习惯"
        case .knowledgeBase: return "把读到的、看到的，慢慢整理成自己的知识"
        case .empty: return "不生成文件，直接用你已有的文件夹"
        }
    }

    /// 模板卡上露出的四个文件夹；persona 把「关于我」放到第一格。
    var highlightFolders: [String] {
        switch self {
        case .notes: return ["收件箱", "笔记", "附件", "模板"]
        case .notesPersona: return ["关于我", "收件箱", "笔记", "附件"]
        case .knowledgeBase: return ["raw", "随手记", "文献笔记", "永久笔记"]
        case .empty: return []
        }
    }

    var folders: [String] {
        switch self {
        case .notes:
            return ["收件箱", "笔记", "附件", "模板"]
        case .notesPersona:
            return ["收件箱", "笔记", "附件", "模板", "关于我", "关于我/素材"]
        case .knowledgeBase:
            return ["raw", "随手记", "文献笔记", "永久笔记", "附件"]
        case .empty:
            return []
        }
    }

    var files: [(path: String, content: String)] {
        switch self {
        case .notes:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.agentsRules),
                ("模板/会议记录.md", Self.meetingTemplate),
                ("模板/读书笔记.md", Self.readingTemplate),
                ("模板/想法.md", Self.ideaTemplate),
            ]
        case .notesPersona:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.agentsRules + "\n" + Self.interviewRules),
                ("模板/会议记录.md", Self.meetingTemplate),
                ("模板/读书笔记.md", Self.readingTemplate),
                ("模板/想法.md", Self.ideaTemplate),
                ("关于我/00-索引.md", Self.personaIndex),
                ("关于我/01-我是谁.md", Self.personaWho),
                ("关于我/02-时间线.md", Self.personaTimeline),
                ("关于我/03-性格与价值观.md", Self.personaValues),
                ("关于我/04-思维与决策.md", Self.personaThinking),
                ("关于我/05-表达风格.md", Self.personaStyle),
                ("关于我/06-品味与偏好.md", Self.personaTaste),
                ("关于我/07-关系.md", Self.personaRelations),
                ("关于我/08-问答.md", Self.personaQA),
                ("关于我/09-目标.md", Self.personaGoals),
            ]
        case .knowledgeBase:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.knowledgeAgentsRules),
                ("Index.md", Self.knowledgeIndex),
                ("Log.md", Self.knowledgeLog),
            ]
        case .empty:
            return []
        }
    }

    // MARK: - Shared copy

    private static let guide = """
    # 使用说明

    - 在 app 里新建、编辑、删除笔记。
    - 写 [[另一篇笔记]] 可以互相链接；笔记底部会显示反向链接。
    - 「收件箱」放随手记，「笔记」放整理后的内容，「附件」放图片和 PDF。
    - Agent 也能读写这个库：在对话里说「记到 Wiki」即可。
    - 「模板」里是会议记录、读书笔记、想法三种笔记骨架，可以直接复制。
    """

    private static let agentsRules = """
    # Wiki 使用约定

    这是一个由 Agents Anywhere 同步的 markdown 知识库。用户可能正在手机 app 里查看同一批文件。

    ## 规则

    - 写入前先读文件；不要覆盖没有读过的内容。
    - 不要删除或重命名文件；需要整理时先询问用户。
    - 笔记之间使用 [[双链]] 连接。
    - 新笔记先放进「收件箱」，整理后再移动到「笔记」。
    - 图片放进「附件」，用相对路径引用。
    - 不要在笔记里引用「素材」目录的路径。
    """

    private static let interviewRules = """
    ## 关于我：访谈规则

    仅在用户要求填写「关于我」时执行。

    - 以朋友聊天的方式提问：陈述句，不用问号，不用「吗」「呢」。
    - 每轮最多问 3 个问题，回答后接着聊，不逐条打勾。
    - 顺序：先问容易说的事实，再问偏好和观点。
    - 每个问题附一个例子，方便开口。
    - 用户说跳过，就留空，不再追问。
    - 回答比较笼统时，最多再问一次。
    - 每写完一篇，复述确认，并更新 00-索引.md。
    - 只记录用户说过的，不评价、不替用户总结。
    - 「表达风格」里的例句保留原样。
    - 健康、收入、家庭这些，用户不提就不问。

    ## 称呼

    - 优先读取 00-索引.md 的 `称呼` 字段；存在则直接使用，不再询问。
    - 仅从账号显示名得到的称呼视为暂定：先用，并说明可以更换。
    - 用户改口时立即使用新称呼，并更新索引。
    - 不从邮箱、手机号、用户名推断姓名。

    ## 访谈开场

    - 已有称呼：用「重新认识一下」开场，说明这次想多了解一些，不重复询问称呼。
    - 没有称呼：用「认识一下」开场，第一问询问称呼。
    """

    private static let meetingTemplate = """
    # 会议记录

    - 时间：
    - 参与人：
    - 主题：

    ## 结论

    ## 待办

    - [ ]
    """

    private static let readingTemplate = """
    # 读书笔记

    - 书名：
    - 作者：
    - 读完时间：

    ## 核心观点

    ## 我的想法

    ## 相关笔记
    """

    private static let ideaTemplate = """
    # 想法

    - 日期：
    - 触发：

    ## 内容

    ## 下一步
    """

    private static let personaIndex = """
    # 关于我

    称呼：
    蒸馏版本：未开始
    完成度：0/6

    ## 目录

    - [[01-我是谁]]
    - [[02-时间线]]
    - [[03-性格与价值观]]
    - [[04-思维与决策]]
    - [[05-表达风格]]
    - [[06-品味与偏好]]
    - [[07-关系]]
    - [[08-问答]]
    - [[09-目标]]

    > 访谈完成后，把「完成度」改成实际篇数；有改动的日子更新「蒸馏版本」。
    """

    private static let personaWho = """
    # 我是谁

    > 1. 你希望我怎么称呼你，现在主要在忙什么
    > 2. 如果只能用一句话介绍自己，你会怎么说
    > 3. 你最拿得出手的两样东西是什么，技能、作品、经历都算

    ## 称呼

    ## 一句话介绍

    ## 擅长与作品

    ## 当前重心
    """

    private static let personaTimeline = """
    # 时间线

    > 1. 过去几年里，哪件事对你影响最大
    > 2. 有没有哪个决定，现在回看是转折点
    > 3. 有没有一段经历，你常讲给别人听

    ## 重要经历

    ## 转折点

    ## 常讲的故事
    """

    private static let personaValues = """
    # 性格与价值观

    > 1. 朋友一般怎么评价你，好的坏的都可以说
    > 2. 什么情况下，你会决定不再和一个人来往
    > 3. 做选择时你最看重什么，钱、自由、被认可、安全感、成长，可以排个序
    > 4. 你觉得自己最大的缺点是什么，它带来过什么影响

    ## 朋友眼中的我

    ## 底线

    ## 选择排序

    ## 缺点与影响
    """

    private static let personaThinking = """
    # 思维与决策

    > 1. 遇到复杂问题，你通常先做什么
    > 2. 你更信数据还是直觉，举个例子说说
    > 3. 有没有常用的思考方法，或者一句常挂在嘴边的原则
    > 4. 什么情况下你会推翻自己原来的判断

    ## 第一步

    ## 数据与直觉

    ## 常用原则

    ## 推翻判断的条件
    """

    private static let personaStyle = """
    # 表达风格

    > 贴 10–20 句你最近说过的话就好，日常的就行。我会据此归纳用词和句式。

    ## 常用词

    ## 句式习惯

    ## 例句

    ## 不会用的词或语气
    """

    private static let personaTaste = """
    # 品味与偏好

    > 1. 最近喜欢什么，随便说几样
    > 2. 有哪些东西你明确不喜欢
    > 3. 做选择时，审美和实用怎么权衡

    ## 喜欢

    ## 不喜欢

    ## 取舍
    """

    private static let personaRelations = """
    # 关系

    > 只记录你愿意写的人；不想写就留空。

    ## 重要的人

    ## 相处方式
    """

    private static let personaQA = """
    # 问答

    > 1. 朋友找你借钱，你一般怎么处理
    > 2. 有人当众否定你的方案，你第一反应是什么
    > 3. 突然多出一天空闲，你会怎么安排
    > 4. 你怎么判断一个人靠不靠谱
    > 5. 最近一次让你觉得兴奋的事是什么

    ## 借钱

    ## 被否定

    ## 空闲的一天

    ## 判断一个人

    ## 最近兴奋的事
    """

    private static let personaGoals = """
    # 目标

    > 1. 长期想做成什么
    > 2. 今年最想完成的三件事
    > 3. 现在最大的阻碍是什么

    ## 长期

    ## 今年

    ## 阻碍
    """

    private static let knowledgeAgentsRules = """
    # 知识库使用约定

    这是一个由 Agents Anywhere 同步的 markdown 知识库。用户可能正在手机 app 里查看同一批文件。

    ## 目录

    - `raw/`：原始资料收件箱，agent 只读，不修改、不移动、不删除。
    - `随手记/`：快速记录，允许粗糙。
    - `文献笔记/`：消化多篇随手记或资料后的整理稿。
    - `永久笔记/`：可以长期引用的结论。
    - `附件/`：图片与 PDF。
    - `Index.md`：主题目录，由 agent 重建。

    ## 规则

    - 写入前先读文件；不要覆盖没有读过的内容。
    - 笔记之间使用 [[双链]]。
    - 不要在笔记里引用 `raw/` 的路径；需要图片时复制到 `附件/`。
    - 提升笔记等级（随手记 → 文献 → 永久）前先询问用户。
    - 每次写入在 `Log.md` 追加一行：`- 日期 | agent | 做了什么`。
    """

    private static let knowledgeIndex = """
    # 索引

    按主题列出所有笔记，每条一句话。由 agent 维护。

    ## 未分类
    """

    private static let knowledgeLog = """
    # 变更记录

    只追加，不修改。格式：`- 日期 | agent | 做了什么`
    """
}

```
