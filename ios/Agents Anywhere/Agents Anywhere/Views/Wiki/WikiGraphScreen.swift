import SwiftUI
import UIKit

// 图谱页的外壳：全屏画布 + 悬浮导航/tab + 图例 sheet + 底部选中胶囊。
// 画布、模拟和绘制在 WikiGraphVisual.swift（graph-cosmos 的移植）。

// MARK: - Info panel

/// 图例、统计和质感开关：不常驻，收在导航栏的「图例」按钮后面（系统 sheet）。
struct WikiGraphInfoPanel: View {
    @ObservedObject var sim: WikiGraphSim

    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("图例与统计")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.header(scheme))
            stats
            legend
            labelToggle
            effectToggle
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
                let color = dark ? tp.dark : tp.rgb
                HStack(spacing: 6) {
                    Circle().fill(color.color()).frame(width: 8, height: 8)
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

    @ViewBuilder private var labelToggle: some View {
        Rectangle()
            .fill(WikiStyle.cardBorder(scheme))
            .frame(height: 1 / UIScreen.main.scale)
        Toggle(isOn: $sim.labelsOn) {
            VStack(alignment: .leading, spacing: 1) {
                Text("节点标签")
                    .font(WikiStyle.font(14))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("显示核心与高度数节点的名称")
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
        }
    }

    @ViewBuilder private var effectToggle: some View {
        Rectangle()
            .fill(WikiStyle.cardBorder(scheme))
            .frame(height: 1 / UIScreen.main.scale)
        if dark {
            Toggle(isOn: Binding(get: { sim.nebulaOn }, set: { sim.setNebula($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("星云效果")
                        .font(WikiStyle.font(14))
                        .foregroundStyle(WikiStyle.ink(scheme))
                    Text("关闭后只保留星点与连线")
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                }
            }
            Toggle(isOn: $sim.starsOn) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("星点背景")
                        .font(WikiStyle.font(14))
                        .foregroundStyle(WikiStyle.ink(scheme))
                    Text("关闭后不显示背景星、银河带与流星")
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                }
            }
        } else {
            Toggle(isOn: $sim.cellsOn) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("细胞质感")
                        .font(WikiStyle.font(14))
                        .foregroundStyle(WikiStyle.ink(scheme))
                    Text("关闭后为清透圆点")
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                }
            }
        }
    }
}

// MARK: - Page

/// 图谱是平移面：系统侧滑返回会在「从屏幕左缘往右拖节点」时抢手势，
/// 把整页 pop 掉。图谱页显示期间禁用它；导航栏返回按钮照常可用。
private struct WikiGraphPopGestureControl: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.setPopEnabled(false)
    }

    final class Controller: UIViewController {
        private weak var navigation: UINavigationController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            setPopEnabled(false)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            navigation?.interactivePopGestureRecognizer?.isEnabled = true
        }

        func setPopEnabled(_ enabled: Bool) {
            if navigation == nil { navigation = enclosingNavigation() }
            navigation?.interactivePopGestureRecognizer?.isEnabled = enabled
        }

        private func enclosingNavigation() -> UINavigationController? {
            var current: UIViewController? = self
            while let vc = current {
                if let nav = vc as? UINavigationController { return nav }
                if let nav = vc.navigationController { return nav }
                current = vc.parent
            }
            return nil
        }
    }
}

struct WikiGraphScreen: View {
    @StateObject private var sim = WikiGraphSim()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var showsDemoNotice = false
    @State private var showsLegend = false
    @State private var showsRelated = false

    /// 常驻壳不会自动停离屏页面：页面在栈顶、tab 可见、app 在前台、图例 sheet
    /// 没盖住图谱，四者同时成立才驱动。
    private var isActive: Bool {
        appeared && shellTabVisible && scenePhase == .active && !showsLegend
    }

    var body: some View {
        // Full bleed: the canvas draws under the floating navigation bar and
        // the system tab bar, which stay glass over the graph. The selected
        // note's card label is the open action; the counts float at the bottom.
        ZStack(alignment: .bottom) {
            WikiGraphCanvas(sim: sim, isActive: isActive) { _ in showsDemoNotice = true }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            statsChip
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .background(WikiGraphPopGestureControl())
        .navigationTitle("关系图谱")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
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
                // Same switch tint as the Settings rows; the sheet otherwise
                // inherits the page's primary (white in dark) tint.
                .tint(SettingsStyle.controlTint(scheme))
                .presentationDetents([.height(500), .medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showsRelated) {
            if let selection = sim.selected {
                WikiGraphRelatedSheet(sim: sim, index: selection) { _ in
                    showsRelated = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        showsDemoNotice = true
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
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

    /// 底部统计：白纸卡 + 1 物理像素发丝 + 轻影（深色为深纸底 + 白 14% 发丝）。
    /// 选中节点后追加「· 关联 X 篇」，整张卡可点开关联笔记。
    private var statsChip: some View {
        Group {
            if let selection = sim.selected {
                Button { showsRelated = true } label: {
                    statsChipContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看 \(sim.displayName(selection)) 的关联笔记")
            } else {
                statsChipContent.allowsHitTesting(false)
            }
        }
        .padding(.bottom, 8)
    }

    private var statsChipContent: some View {
        HStack(spacing: 0) {
            (Text("\(sim.noteCount)")
                .font(WikiStyle.font(12, weight: .medium))
                .foregroundColor(WikiStyle.ink(scheme))
             + Text(" 篇笔记 · ")
                .font(WikiStyle.font(12))
                .foregroundColor(WikiStyle.secondary(scheme))
             + Text("\(sim.edgeCount)")
                .font(WikiStyle.font(12, weight: .medium))
                .foregroundColor(WikiStyle.ink(scheme))
             + Text(" 条链接")
                .font(WikiStyle.font(12))
                .foregroundColor(WikiStyle.secondary(scheme)))
            if sim.selected != nil {
                Text(" · 关联 ")
                    .font(WikiStyle.font(12))
                    .foregroundColor(WikiStyle.secondary(scheme))
                Text("\(sim.selectedLinks)")
                    .font(WikiStyle.font(12, weight: .medium))
                    .foregroundColor(WikiStyle.ink(scheme))
                Text(" 篇")
                    .font(WikiStyle.font(12))
                    .foregroundColor(WikiStyle.secondary(scheme))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: sim.selected)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(WikiStyle.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    scheme == .dark
                        ? Color.white.opacity(0.14)
                        : WikiStyle.cardBorder(scheme),
                    lineWidth: 1 / UIScreen.main.scale
                )
        )
        .shadow(
            color: .black.opacity(scheme == .dark ? 0.40 : 0.07),
            radius: 8,
            x: 0,
            y: 3
        )
    }
}

// MARK: - Related notes

/// 选中节点的关联笔记列表；点一行打开（演示版由页面弹提示）。
struct WikiGraphRelatedSheet: View {
    @ObservedObject var sim: WikiGraphSim
    let index: Int
    let onOpen: (Int) -> Void

    @Environment(\.colorScheme) private var scheme

    private var links: [Int] { sim.linkedNotes(index) }
    private var hairline: Color {
        scheme == .dark ? Color.white.opacity(0.12) : WikiStyle.cardBorder(scheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("关联笔记")
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.header(scheme))
                Text("\(links.count) 篇")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 10)

            if links.isEmpty {
                Text("这篇笔记还没有关联")
                    .font(WikiStyle.font(14))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 30)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(links, id: \.self) { i in
                            Button { onOpen(i) } label: {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(sim.nodeColor(i).color())
                                        .frame(width: 8, height: 8)
                                    Text(sim.displayName(i))
                                        .font(WikiStyle.font(15))
                                        .foregroundStyle(WikiStyle.ink(scheme))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(wikiGraphTopics[sim.topic[i]].name)
                                        .font(WikiStyle.font(12))
                                        .foregroundStyle(WikiStyle.secondary(scheme))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 20)
                                .frame(height: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Rectangle()
                                .fill(hairline)
                                .frame(height: 1 / UIScreen.main.scale)
                                .padding(.leading, 38)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WikiStyle.background(scheme))
    }
}

#Preview("Wiki · 关系图谱") { WikiGraphScreen() }
#Preview("Wiki · 关系图谱 暗色") { WikiGraphScreen().preferredColorScheme(.dark) }
