import Foundation
import SwiftUI

// 纸张物件：文件夹、折角纸页、封蜡。
// 画法向 Claude 官方的信封靠：淡铅笔线、暖纸色、一枚陶土色封蜡。

// MARK: - Folder shapes

/// 文件夹卡片的外轮廓：左上角立着一个标签页。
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
        let bodyRadius = min(corner, min(r.width, r.height) / 3)
        let tabRadius = min(tabCorner, min(tabHeight, tabWidth) / 2)
        let tw = min(tabWidth, r.width * 0.62)

        var path = Path()
        path.move(to: CGPoint(x: r.minX, y: r.minY + tabHeight))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + tabRadius))
        path.addQuadCurve(
            to: CGPoint(x: r.minX + tabRadius, y: r.minY),
            control: CGPoint(x: r.minX, y: r.minY)
        )
        path.addLine(to: CGPoint(x: r.minX + tw - tabRadius, y: r.minY))
        path.addQuadCurve(
            to: CGPoint(x: r.minX + tw, y: r.minY + tabRadius),
            control: CGPoint(x: r.minX + tw, y: r.minY)
        )
        path.addLine(to: CGPoint(x: r.minX + tw, y: r.minY + tabHeight))
        path.addLine(to: CGPoint(x: r.maxX - bodyRadius, y: r.minY + tabHeight))
        path.addQuadCurve(
            to: CGPoint(x: r.maxX, y: r.minY + tabHeight + bodyRadius),
            control: CGPoint(x: r.maxX, y: r.minY + tabHeight)
        )
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - bodyRadius))
        path.addQuadCurve(
            to: CGPoint(x: r.maxX - bodyRadius, y: r.maxY),
            control: CGPoint(x: r.maxX, y: r.maxY)
        )
        path.addLine(to: CGPoint(x: r.minX + bodyRadius, y: r.maxY))
        path.addQuadCurve(
            to: CGPoint(x: r.minX, y: r.maxY - bodyRadius),
            control: CGPoint(x: r.minX, y: r.maxY)
        )
        path.closeSubpath()
        return path
    }
}

/// 只用文件夹的标签页区域，用来给标签上色。
struct WikiFolderTabShape: Shape {
    var tabWidth: CGFloat = 84
    var tabHeight: CGFloat = 24
    var tabCorner: CGFloat = 10

    func path(in rect: CGRect) -> Path {
        let tw = min(tabWidth, rect.width)
        let tr = min(tabCorner, min(tabHeight, tw) / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + tabHeight))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tr))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + tr, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.minX + tw - tr, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + tw, y: rect.minY + tr),
            control: CGPoint(x: rect.minX + tw, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.minX + tw, y: rect.minY + tabHeight))
        path.closeSubpath()
        return path
    }
}

// MARK: - Sheet with a folded corner

/// 一张纸：右上角折下来一个角。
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
        path.move(to: CGPoint(x: r.minX + radius, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - f, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + f))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: r.maxX - radius, y: r.maxY),
            control: CGPoint(x: r.maxX, y: r.maxY)
        )
        path.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
        path.addQuadCurve(
            to: CGPoint(x: r.minX, y: r.maxY - radius),
            control: CGPoint(x: r.minX, y: r.maxY)
        )
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        path.addQuadCurve(
            to: CGPoint(x: r.minX + radius, y: r.minY),
            control: CGPoint(x: r.minX, y: r.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// 折角翻下来的三角，放在纸页右上角。
struct WikiFoldFlapShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Wax seal

/// 陶土色封蜡：边缘有一点不规则，中间压一枚对勾。
struct WikiSeal: View {
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            WikiSealShape()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.84, green: 0.45, blue: 0.31),
                            WikiStyle.accent,
                            Color(red: 0.72, green: 0.36, blue: 0.23),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            WikiSealShape()
                .stroke(Color.black.opacity(0.12), lineWidth: 0.6)
                .padding(0.5)
            Circle()
                .stroke(Color.white.opacity(0.26), lineWidth: 0.6)
                .frame(width: size * 0.62, height: size * 0.62)
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.32, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.94))
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(0.16), radius: 1.4, x: 0, y: 0.8)
        .accessibilityLabel(Text("已同步"))
    }
}

private struct WikiSealShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let lobes = 20
        var path = Path()
        for index in 0..<lobes {
            let angle = (Double(index) / Double(lobes)) * 2 * .pi - .pi / 2
            let wobble = 1 + 0.035 * sin(Double(index) * 2.7)
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius * wobble,
                y: center.y + CGFloat(sin(angle)) * radius * wobble
            )
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Empty vault illustration

/// 空库的插画：一只敞开的文件夹，里面夹着两张写过字的纸，前片压着一枚封蜡。
struct WikiFolderIllustration: View {
    let scheme: ColorScheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            backPanel
            noteSheet(width: 192, height: 150, rotation: 2.4, x: 74, y: 38, accented: false)
            noteSheet(width: 200, height: 154, rotation: -2.0, x: 54, y: 32, accented: true)
            frontPanel
            WikiSeal(size: 22)
                .offset(x: 230, y: 166)
            Text("wiki")
                .font(WikiStyle.mono(9, weight: .medium))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .offset(x: 36, y: 15)
        }
        .frame(width: 300, height: 200)
        .accessibilityHidden(true)
    }

    private var backPanel: some View {
        WikiFolderIllustrationBack()
            .fill(WikiStyle.folderGradient(scheme))
            .overlay {
                WikiFolderIllustrationBack()
                    .stroke(WikiStyle.inkLine(scheme), lineWidth: 1.5)
            }
            .frame(width: 300, height: 200)
            .shadow(color: .black.opacity(0.05), radius: 10, y: 5)
    }

    private func noteSheet(
        width: CGFloat,
        height: CGFloat,
        rotation: Double,
        x: CGFloat,
        y: CGFloat,
        accented: Bool
    ) -> some View {
        let lineColor = WikiStyle.inkLine(scheme).opacity(0.45)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(WikiStyle.card(scheme))
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(WikiStyle.inkLine(scheme).opacity(0.8), lineWidth: 1.2)

            VStack(alignment: .leading, spacing: 11) {
                Capsule()
                    .fill(WikiStyle.inkLine(scheme))
                    .frame(width: 84, height: 4)
                Capsule()
                    .fill(lineColor)
                    .frame(width: 120, height: 2)
                Capsule()
                    .fill(accented ? WikiStyle.accent.opacity(0.9) : lineColor)
                    .frame(width: accented ? 96 : 108, height: 2.5)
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
        .shadow(color: .black.opacity(0.05), radius: 4, x: 0, y: 1)
        .rotationEffect(.degrees(rotation))
        .offset(x: x, y: y)
    }

    private var frontPanel: some View {
        WikiFolderIllustrationFront()
            .fill(WikiStyle.folderFrontGradient(scheme))
            .overlay {
                WikiFolderIllustrationFront()
                    .stroke(WikiStyle.inkLine(scheme), lineWidth: 1.5)
            }
            .frame(width: 300, height: 100)
            .offset(y: 100)
            .shadow(color: .black.opacity(0.07), radius: 6, x: 0, y: -2)
    }
}

/// 文件夹后片：圆角矩形 + 左上角标签页。
private struct WikiFolderIllustrationBack: Shape {
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 16
        let tabTop: CGFloat = 10
        let tabLeft: CGFloat = 24
        let tabRight: CGFloat = 116
        let bodyTop = rect.minY + 30

        var path = Path()
        path.move(to: CGPoint(x: tabLeft, y: bodyTop))
        path.addLine(to: CGPoint(x: tabLeft, y: tabTop + 6))
        path.addQuadCurve(
            to: CGPoint(x: tabLeft + 6, y: tabTop),
            control: CGPoint(x: tabLeft, y: tabTop)
        )
        path.addLine(to: CGPoint(x: tabRight - 6, y: tabTop))
        path.addQuadCurve(
            to: CGPoint(x: tabRight, y: tabTop + 6),
            control: CGPoint(x: tabRight, y: tabTop)
        )
        path.addLine(to: CGPoint(x: tabRight, y: bodyTop))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: bodyTop))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: bodyTop + radius),
            control: CGPoint(x: rect.maxX, y: bodyTop)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - radius),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: bodyTop + radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + radius, y: bodyTop),
            control: CGPoint(x: rect.minX, y: bodyTop)
        )
        path.closeSubpath()
        return path
    }
}

/// 文件夹前片：上沿微微拱起，下沿圆角。
private struct WikiFolderIllustrationFront: Shape {
    func path(in rect: CGRect) -> Path {
        let radius: CGFloat = 14
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + 8))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + 8),
            control: CGPoint(x: rect.midX, y: rect.minY - 3)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - radius),
            control: CGPoint(x: rect.minX, y: rect.maxY)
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
