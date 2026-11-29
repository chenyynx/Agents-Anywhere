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

    @ViewBuilder private var effectToggle: some View {
        Rectangle()
            .fill(WikiStyle.cardBorder(scheme))
            .frame(height: 1 / UIScreen.main.scale)
        if dark {
            Toggle(isOn: $sim.nebulaOn) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("星云效果")
                        .font(WikiStyle.font(14))
                        .foregroundStyle(WikiStyle.ink(scheme))
                    Text("关闭后只保留星点与连线")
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

// MARK: - Selection capsule

/// 选中节点：底部居中的悬浮小胶囊，只留色点、标题和「打开 ›」，
/// 系统液态玻璃，整颗可点。
struct WikiGraphSelectionBar: View {
    @ObservedObject var sim: WikiGraphSim
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let selection = sim.selected {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Button(action: onOpen) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(sim.nodeColor(selection).color())
                            .frame(width: 7, height: 7)
                        Text(sim.displayName(selection))
                            .font(WikiStyle.font(13, weight: .medium))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 3) {
                            Text("打开")
                                .font(WikiStyle.font(13, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(WikiStyle.accent)
                        .padding(.leading, 6)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开笔记 \(sim.displayName(selection))")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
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
        ZStack(alignment: .bottom) {
            // Full bleed: the canvas draws under the floating navigation bar
            // and the system tab bar, which stay glass over the graph.
            WikiGraphCanvas(sim: sim, isActive: isActive)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
            WikiGraphSelectionBar(sim: sim) { showsDemoNotice = true }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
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
                .presentationDetents([.height(360), .medium])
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
#Preview("Wiki · 关系图谱 暗色") { WikiGraphScreen().preferredColorScheme(.dark) }
