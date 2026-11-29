import SwiftUI
import UIKit

// 图谱页的外壳：全屏画布 + 悬浮导航/tab + 图例 sheet + 底部统计/标签纸卡。
// 画布、模拟和绘制在 WikiGraphVisual.swift（graph-cosmos 的移植）。

// MARK: - Info panel

/// 图例、统计和质感开关：不常驻，收在导航栏的「图例」按钮后面（系统 sheet）。
struct WikiGraphInfoPanel: View {
    @ObservedObject var sim: WikiGraphSim

    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("图例与统计")
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.header(scheme))
                stats
                legend
                effectToggle
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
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
            ForEach(sim.topics.indices, id: \.self) { i in
                let tp = sim.topics[i]
                let color = dark ? tp.dark : tp.rgb
                HStack(spacing: 6) {
                    Circle().fill(color.color()).frame(width: 8, height: 8)
                    Text(WikiGraphBuilder.topicDisplayName(tp.name))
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
        // Do not toggle here: SwiftUI may update this offscreen representable
        // while a pushed note covers the graph, which would kill the note's
        // edge-back gesture. viewDidAppear/viewWillDisappear own the lifetime.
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
    let model: WikiModel
    @Binding var path: [WikiRoute]

    @StateObject private var sim = WikiGraphSim()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var loaded = false
    @State private var loadError: String?
    @State private var showsLegend = false
    @State private var showsRelated = false
    @State private var relatedPath: String?

    /// 常驻壳不会自动停离屏页面：页面在栈顶、tab 可见、app 在前台、图例 sheet
    /// 没盖住图谱，四者同时成立才驱动。
    private var isActive: Bool {
        appeared && shellTabVisible && scenePhase == .active && !showsLegend && !showsRelated && path.count == 1
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if loaded, sim.noteCount > 0 {
                // Full bleed: the canvas draws under the floating navigation bar
                // and the system tab bar, which stay glass over the graph.
                WikiGraphCanvas(sim: sim, isActive: isActive) { open($0) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                statsChip
            } else if loaded {
                emptyGraphView
            } else if let loadError {
                loadErrorView(loadError)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .background(WikiGraphPopGestureControl())
        .navigationTitle("关系图谱")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if loaded {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showsLegend = true } label: {
                        AppSymbol("anthropicon.info", size: 17)
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .frame(width: 28, height: 28)
                    }
                    .accessibilityLabel("图例")
                }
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
        .sheet(isPresented: $showsRelated, onDismiss: { relatedPath = nil }) {
            if let relatedPath {
                WikiGraphRelatedSheet(sim: sim, path: relatedPath) { index in
                    showsRelated = false
                    let notePath = sim.nodePath(index)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(280))
                        if !notePath.isEmpty { path.append(.note(notePath)) }
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .task { await loadGraph() }
        .onChange(of: path.count) { oldCount, count in
            // Returning from a pushed note: refresh titles/links without
            // losing the view. The initial 0 -> 1 push must not re-fetch.
            if loaded, oldCount == 2, count == 1 {
                Task { await reloadGraph() }
            }
        }
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
        .onChange(of: reduceMotion) { _, v in sim.reduceMotion = v }
    }

    private func open(_ index: Int) {
        let notePath = sim.nodePath(index)
        guard !notePath.isEmpty else { return }
        path.append(.note(notePath))
    }

    private func reloadGraph() async {
        do {
            let graph = try await model.graphData()
            sim.reload(graph: graph)
        } catch {
            // Keep the current snapshot; the note page reports its own errors.
        }
    }

    private func loadGraph() async {
        guard !loaded else { return }
        // Paint the last graph immediately, then refresh it in the background.
        if let cached = model.cachedGraphData() {
            sim.reload(graph: cached)
            loadError = nil
            loaded = true
        }
        do {
            let graph = try await model.graphData()
            if loaded {
                sim.reload(graph: graph)
            } else {
                sim.load(graph: graph)
                loaded = true
            }
            loadError = nil
        } catch is CancellationError {
            return
        } catch {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
            if !loaded { loadError = error.localizedDescription }
        }
    }

    private var emptyGraphView: some View {
        VStack(spacing: 8) {
            Text("这个库还没有笔记")
                .font(WikiStyle.font(15, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
            Text("写一篇笔记、加上 [[链接]]，图谱就会出现。")
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadErrorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Text("图谱加载失败")
                .font(WikiStyle.font(15, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
            Text(message)
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .multilineTextAlignment(.center)
            Button("重试") {
                loadError = nil
                Task { await loadGraph() }
            }
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.accent)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 底部两张纸卡：统计（选中后可点开关联笔记）+ 独立的节点标签开关。
    private var statsChip: some View {
        HStack(spacing: 8) {
            Group {
                if let selection = sim.selected {
                    Button {
                        relatedPath = sim.nodePath(selection)
                        showsRelated = true
                    } label: {
                        statsLabel
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看 \(sim.displayName(selection)) 的关联笔记")
                } else {
                    statsLabel.allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(paperChip)
            .overlay(paperChipBorder)
            .shadow(color: chipShadow, radius: 8, x: 0, y: 3)

            Button { sim.labelsOn.toggle() } label: {
                // No symbol: `textformat` renders as the localized 格式 in
                // zh-Hans, which read as a second word next to 标签. The copy
                // is the action — what a tap does, not the current state.
                Text(sim.labelsOn ? String(localized: "隐藏标签") : String(localized: "显示标签"))
                    .font(WikiStyle.font(12, weight: sim.labelsOn ? .medium : .regular))
                    .foregroundStyle(sim.labelsOn ? WikiStyle.ink(scheme) : WikiStyle.secondary(scheme))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(paperChip)
            .overlay(paperChipBorder)
            .shadow(color: chipShadow, radius: 8, x: 0, y: 3)
            .accessibilityLabel(sim.labelsOn ? String(localized: "隐藏节点标签") : String(localized: "显示节点标签"))
            .sensoryFeedback(.selection, trigger: sim.labelsOn)
        }
        .padding(.bottom, 8)
    }

    private var paperChip: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(WikiStyle.card(scheme))
    }

    private var paperChipBorder: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(
                scheme == .dark ? Color.white.opacity(0.14) : WikiStyle.cardBorder(scheme),
                lineWidth: 1 / UIScreen.main.scale
            )
    }

    private var chipShadow: Color {
        .black.opacity(scheme == .dark ? 0.40 : 0.07)
    }

    private var statsLabel: some View {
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
            if sim.truncated {
                Text(" · 文件数已达上限")
                    .font(WikiStyle.font(12))
                    .foregroundColor(WikiStyle.secondary(scheme))
            }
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
    }
}

// MARK: - Related notes

/// 选中节点的关联笔记列表；点一行打开对应笔记。
struct WikiGraphRelatedSheet: View {
    @ObservedObject var sim: WikiGraphSim
    let path: String
    let onOpen: (Int) -> Void

    @Environment(\.colorScheme) private var scheme

    private var index: Int? { sim.paths.firstIndex(of: path) }
    private var links: [Int] { index.map { sim.linkedNotes($0) } ?? [] }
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

            if index == nil {
                Text("这篇笔记已不在图谱里")
                    .font(WikiStyle.font(14))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 30)
                Spacer(minLength: 0)
            } else if links.isEmpty {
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
                                    Text(WikiGraphBuilder.topicDisplayName(sim.topics[sim.topic[i]].name))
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
