import SwiftUI
import UIKit

// 引导 + 创建：一条两步流。纸张底、白卡、发丝线，颜色来自 WikiStyle。
// 第 2 步的模板是一排可滑动的彩色卡片，选中时抬起。

// MARK: - Controls

struct WikiPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

/// 主操作：沿用 AA 的深色玻璃胶囊（侧栏「新建会话」同一 token）。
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
            .foregroundStyle(WikiStyle.prominentLabel(scheme))
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(.capsule)
        }
        .buttonStyle(WikiPressStyle())
        .glassEffect(
            .regular.tint(WikiStyle.prominentFill(scheme)).interactive(),
            in: .capsule
        )
        .opacity(enabled ? 1 : 0.4)
        .allowsHitTesting(enabled && !loading)
    }
}

struct WikiLearnLink: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button("了解 Wiki", action: action)
            .font(WikiStyle.font(13))
            .foregroundStyle(WikiStyle.secondary(scheme))
            .buttonStyle(.plain)
            .frame(minHeight: 32)
            .accessibilityHint("打开 Wiki 使用说明")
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
    @State private var connectorId: String?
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
            WikiStyle.background(scheme).ignoresSafeArea()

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
                Button("已有库？挂载文件夹") {
                    template = .empty
                    go(.setup)
                }
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .buttonStyle(.plain)
                .frame(minHeight: 32)
            } else {
                Text("创建后，Agent 可以直接读写这个库。")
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

    /// 上下两个 Spacer 把演示卡放在页面中部；内容本身足够高，不会出现大空洞。
    private var spaciousIntro: some View {
        VStack(spacing: 0) {
            introHeader
            Spacer(minLength: 24)
            WikiOnboardingDemo()
            Spacer(minLength: 24)
        }
    }

    private var compactIntro: some View {
        VStack(spacing: 0) {
            introHeader
            WikiOnboardingDemo()
                .padding(.top, 28)
                .padding(.bottom, 8)
        }
    }

    private var introHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("你的 Wiki")
                .font(WikiStyle.font(30, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(WikiStyle.ink(scheme))
            Text("写下想法和资料，\nAgent 也能读懂、接着写。")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    // MARK: Stage 2

    private var setup: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("创建 Wiki")
                    .font(WikiStyle.font(28, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("选择模板和位置")
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 4)

            ScrollView {
                VStack(spacing: 18) {
                    templateDeck
                    locationCard
                }
                .padding(.top, 18)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var templateDeck: some View {
        VStack(spacing: 8) {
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
            .frame(height: 178)

            Text("点卡片预览目录")
                .font(WikiStyle.font(12))
                .foregroundStyle(WikiStyle.secondary(scheme))
        }
    }

    private func templateCard(_ option: WikiTemplate) -> some View {
        let selected = template == option
        let tone = WikiFolderStyle.tone(template: option, scheme: scheme)
        let index = (WikiTemplate.allCases.firstIndex(of: option) ?? 0) + 1
        return Button {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                previewTemplate = option
            }
            selectionTrigger += 1
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    WikiIconTile(tone: tone, size: 30)
                    Spacer(minLength: 8)
                    if selected {
                        selectionMark(true)
                    } else {
                        Text(String(format: "%02d", index))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(tone.color.opacity(0.85))
                    }
                }

                Text(option.structure)
                    .font(WikiStyle.font(15, weight: .semibold))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(2)

                Text(option.detail)
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .lineSpacing(1)
                    .lineLimit(2)

                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(width: 250, height: 150, alignment: .topLeading)
            .background { WikiGlassCard(scheme: scheme) }
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(
                        selected ? WikiStyle.accent : Color.clear,
                        lineWidth: 1.5
                    )
            )
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
            content
                .scaleEffect(phase.isIdentity ? 1 : 0.94)
                .opacity(phase.isIdentity ? 1 : 0.55)
                .rotation3DEffect(
                    .degrees(phase.value * -6),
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
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                    withAnimation(.easeOut(duration: 0.35).delay(0.12)) {
                        previewRowsVisible = true
                    }
                }
        }
    }

    private func templatePreviewCard(_ option: WikiTemplate) -> some View {
        let tone = WikiFolderStyle.tone(template: option, scheme: scheme)
        let rows = previewRows(option)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                WikiIconTile(tone: tone, size: 38)

                VStack(alignment: .leading, spacing: 3) {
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
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(WikiStyle.chip(scheme)))
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(20)

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.horizontal, 20)

            Text("目录预览")
                .font(WikiStyle.font(13, weight: .medium))
                .foregroundStyle(WikiStyle.header(scheme))
                .padding(.horizontal, 20)
                .padding(.top, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if rows.isEmpty {
                        Text("不会生成任何文件")
                            .font(WikiStyle.font(13))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                            .padding(.vertical, 12)
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            previewRow(row)
                                .opacity(previewRowsVisible ? 1 : 0)
                                .offset(y: previewRowsVisible ? 0 : 4)
                                .animation(
                                    .easeOut(duration: 0.3).delay(Double(index) * 0.03),
                                    value: previewRowsVisible
                                )
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 230)
            .scrollIndicators(.hidden)

            HStack(spacing: 10) {
                Text("共 \(option.folders.count) 个文件夹 · \(option.files.count) 个文件")
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                Spacer(minLength: 8)
                Button("使用这个模板") {
                    choosePreview(option)
                }
                .font(WikiStyle.font(15, weight: .medium))
                .foregroundStyle(WikiStyle.prominentLabel(scheme))
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
                .buttonStyle(.plain)
            }
            .padding(20)
        }
        .frame(width: 330)
        .background { WikiPaperCard(scheme: scheme, ruled: false) }
    }

    private struct PreviewRow {
        let name: String
        let depth: Int
        let isFolder: Bool
        let tone: WikiFolderTone
    }

    private func previewRows(_ option: WikiTemplate) -> [PreviewRow] {
        var rows: [PreviewRow] = []
        let folders = option.folders.sorted()
        for folder in folders {
            let parts = folder.split(separator: "/")
            rows.append(
                PreviewRow(
                    name: String(parts.last ?? ""),
                    depth: max(0, parts.count - 1),
                    isFolder: true,
                    tone: WikiFolderStyle.tone(folder: folder, scheme: scheme)
                )
            )
        }
        let rootFiles = option.files
            .map(\.path)
            .filter { !$0.contains("/") }
            .sorted()
        for file in rootFiles {
            rows.append(
                PreviewRow(
                    name: file,
                    depth: 0,
                    isFolder: false,
                    tone: WikiFolderTone(
                        icon: "doc.text",
                        color: WikiStyle.secondary(scheme),
                        soft: WikiStyle.chip(scheme)
                    )
                )
            )
        }
        return rows
    }

    private func previewRow(_ row: PreviewRow) -> some View {
        HStack(spacing: 8) {
            WikiIconTile(tone: row.tone, size: 20)
            Text(row.name)
                .font(WikiStyle.font(13))
                .foregroundStyle(row.isFolder ? WikiStyle.ink(scheme) : WikiStyle.secondary(scheme))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(row.depth) * 14)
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

    private func selectionMark(_ selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(selected ? WikiStyle.accent : Color.clear)
                .frame(width: 20, height: 20)
            Circle()
                .strokeBorder(selected ? Color.clear : WikiStyle.hairline(scheme), lineWidth: 1)
                .frame(width: 20, height: 20)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: selected)
    }

    private var locationCard: some View {
        VStack(spacing: 0) {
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
                locationRow(
                    label: "设备",
                    value: connectorName ?? "选择设备",
                    tone: deviceTone,
                    showsChevron: true
                )
            }
            .buttonStyle(.plain)

            hairline

            HStack(spacing: 12) {
                WikiIconTile(tone: folderTone, size: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text("文件夹")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.header(scheme))
                    TextField("~/AgentsAnywhere/wiki", text: $root)
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)

            hairline

            HStack(spacing: 12) {
                WikiIconTile(tone: nameTone, size: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text("名称")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.header(scheme))
                    TextField("我的 Wiki", text: $name)
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.ink(scheme))
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .shadow(color: AppTheme.controlShadow(scheme), radius: 12, x: 0, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
        )
        .padding(.horizontal, WikiStyle.inset)
    }

    private func locationRow(
        label: String,
        value: String,
        tone: WikiFolderTone,
        showsChevron: Bool
    ) -> some View {
        HStack(spacing: 12) {
            WikiIconTile(tone: tone, size: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.header(scheme))
                Text(value)
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.ink(scheme))
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
        }
        .padding(.horizontal, WikiStyle.inset)
        .frame(minHeight: 60)
        .contentShape(.rect)
    }

    private var deviceTone: WikiFolderTone {
        let online = connectors.first { $0.id == connectorId }?.status == .online
        return WikiFolderTone(
            icon: "desktopcomputer",
            color: online ? WikiStyle.text300(scheme) : WikiStyle.secondary(scheme),
            soft: WikiStyle.chip(scheme)
        )
    }

    private var folderTone: WikiFolderTone {
        WikiFolderTone(icon: "folder", color: WikiStyle.text300(scheme), soft: WikiStyle.chip(scheme))
    }

    private var nameTone: WikiFolderTone {
        WikiFolderTone(icon: "tag", color: WikiStyle.secondary(scheme), soft: WikiStyle.chip(scheme))
    }

    private var hairline: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(height: 0.5)
            .padding(.leading, WikiStyle.inset)
    }

    private var connectorName: String? {
        connectors.first { $0.id == connectorId }?.name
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
    @State private var lifted = false
    @State private var typingTask: Task<Void, Never>?
    @State private var syncPulse = 0

    private let mineLine = "周三前把方案发出去"
    private let agentLine = "已记录，并关联到项目 A"

    var body: some View {
        VStack(spacing: 14) {
            stackedCard
            chipBar

            Text("点「Agent 写」看看")
                .font(WikiStyle.font(12))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .opacity(showsHint ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: showsHint)
        }
        .sensoryFeedback(.selection, trigger: writer)
        .sensoryFeedback(.success, trigger: syncPulse)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("示例笔记：你写下“周三前把方案发出去”，Agent 补充“已记录，并关联到项目 A”，并显示已同步。")
        .onDisappear { typingTask?.cancel() }
    }

    private var stackedCard: some View {
        card
            .background {
                backSheet(fill: WikiStyle.card(scheme), rotation: 2.5, x: 12, y: 11)
            }
            .background {
                backSheet(
                    fill: WikiStyle.blue(scheme).opacity(scheme == .dark ? 0.22 : 0.08),
                    rotation: -2,
                    x: -10,
                    y: 9
                )
            }
            .background { WikiColorWash(scheme: scheme) }
            .scaleEffect(lifted ? 1.012 : 1)
            .animation(.spring(response: 0.5, dampingFraction: 0.8), value: lifted)
            .padding(.horizontal, 12)
    }

    private func backSheet(fill: Color, rotation: Double, x: CGFloat, y: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            )
            .rotationEffect(.degrees(rotation))
            .offset(x: x, y: y)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(WikiStyle.accent)
                    .frame(width: 5, height: 5)
                Text("项目 A 周会")
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                statusView
            }

            Text(mineLine)
                .font(WikiStyle.font(17, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))

            Text("和设计确认首页，预算表更新")
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))

            HStack(spacing: 10) {
                tag("#项目 A", color: WikiStyle.blue(scheme))
                tag("#周会", color: WikiStyle.rose(scheme))
            }

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.vertical, 2)

            HStack(alignment: .top, spacing: 5) {
                if typed.isEmpty {
                    Text("Agent 会接着写在这里…")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                        .transition(.opacity)
                } else {
                    Text(typed)
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.accent)
                        .transition(.opacity)
                }

                if writer == .agent && !showsSync && !reduceMotion {
                    WikiCaret(color: WikiStyle.accent)
                        .padding(.top, 2)
                }
            }
            .frame(minHeight: 21, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsLink {
                HStack(spacing: 4) {
                    Image(systemName: "link")
                        .font(.system(size: 10, weight: .semibold))
                    Text("[[项目 A]]")
                        .font(WikiStyle.font(13, weight: .medium))
                }
                .foregroundStyle(WikiStyle.blue(scheme))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }
        }
        .padding(20)
        .frame(width: 310, alignment: .topLeading)
        .background { WikiGlassCard(scheme: scheme) }
        .contentShape(.rect)
        .onTapGesture {
            choose(writer == .me ? .agent : .me)
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.82), value: showsLink)
    }

    @ViewBuilder private var statusView: some View {
        if showsSync {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                Text("已同步")
            }
            .foregroundStyle(WikiStyle.green(scheme))
            .transition(.opacity)
        } else if writer == .agent && !typed.isEmpty {
            HStack(spacing: 4) {
                Circle()
                    .fill(WikiStyle.blue(scheme))
                    .frame(width: 5, height: 5)
                Text("正在写…")
            }
            .foregroundStyle(WikiStyle.blue(scheme))
            .transition(.opacity)
        } else {
            Text("草稿")
                .foregroundStyle(WikiStyle.secondary(scheme))
        }
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(WikiStyle.font(12, weight: .medium))
            .foregroundStyle(color)
    }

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
                lifted = false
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
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { lifted = true }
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

            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }

            withAnimation(.spring(response: 0.4, dampingFraction: 0.6)) {
                showsSync = true
            }
            syncPulse += 1

            withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) { lifted = false }
        }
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
        VStack(alignment: .leading, spacing: 0) {
            heroPreview
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 12)
                .animation(.easeOut(duration: 0.45), value: appeared)

            Spacer(minLength: 18)

            titleBlock
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 10)
                .animation(.easeOut(duration: 0.45).delay(0.06), value: appeared)

            Spacer(minLength: 18)

            featureCard

            Spacer(minLength: 20)

            actions
                .opacity(appeared ? 1 : 0)
                .animation(.easeOut(duration: 0.4).delay(0.18), value: appeared)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 24)
    }

    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 24) {
            heroPreview
            titleBlock
            featureCard
            actions
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 24)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("还没有 Wiki")
                .font(WikiStyle.font(30, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(WikiStyle.ink(scheme))
            Text("把想法、会议和资料放进一个 markdown 库；\nAgent 也能读写。")
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .lineSpacing(3)
        }
    }

    private var featureCard: some View {
        VStack(spacing: 0) {
            featureRow(
                icon: "doc.text",
                color: WikiStyle.blue(scheme),
                title: "Markdown 文件",
                detail: "保存在 45 服务器，随时带走"
            )
            divider
            featureRow(
                icon: "arrow.left.arrow.right",
                color: WikiStyle.green(scheme),
                title: "Agent 可以读写",
                detail: "在对话里说「记到 Wiki」"
            )
            divider
            featureRow(
                icon: "link",
                color: WikiStyle.rose(scheme),
                title: "双链与反向链接",
                detail: "[[笔记]] 之间互相连接"
            )
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 8)
        .animation(.easeOut(duration: 0.4).delay(0.1), value: appeared)
    }

    private func featureRow(
        icon: String,
        color: Color,
        title: String,
        detail: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(detail)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 56)
    }

    private var divider: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(height: 0.5)
            .padding(.leading, 38)
    }

    private var actions: some View {
        VStack(spacing: 8) {
            WikiPrimaryButton(title: "创建 Wiki", action: onCreate)
            WikiLearnLink(action: onLearn)
                .frame(maxWidth: .infinity)
        }
    }

    /// 一张玻璃卡浮在两团色光上，后面垫一张纸和一张蓝色薄片。
    private var heroPreview: some View {
        ZStack {
            WikiColorWash(scheme: scheme)

            previewSheet(
                fill: WikiStyle.blue(scheme).opacity(scheme == .dark ? 0.22 : 0.08),
                rotation: 4,
                x: 16,
                y: 6
            )
            previewSheet(fill: WikiStyle.card(scheme), rotation: -6, x: -16, y: 10)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(WikiStyle.accent)
                        .frame(width: 5, height: 5)
                    Text("项目 A 周会")
                        .font(WikiStyle.font(13, weight: .medium))
                        .foregroundStyle(WikiStyle.header(scheme))
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .bold))
                        Text("已同步")
                            .font(WikiStyle.font(11, weight: .medium))
                    }
                    .foregroundStyle(WikiStyle.green(scheme))
                }

                Text("周三前把方案发出去")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))

                HStack(spacing: 10) {
                    Text("#项目 A")
                        .foregroundStyle(WikiStyle.blue(scheme))
                    Text("#周会")
                        .foregroundStyle(WikiStyle.rose(scheme))
                }
                .font(WikiStyle.font(12, weight: .medium))

                HStack(spacing: 4) {
                    Image(systemName: "link")
                        .font(.system(size: 10, weight: .semibold))
                    Text("[[项目 A]]")
                        .font(WikiStyle.font(13, weight: .medium))
                }
                .foregroundStyle(WikiStyle.blue(scheme))
            }
            .padding(18)
            .frame(width: 290, height: 150, alignment: .topLeading)
            .background { WikiGlassCard(scheme: scheme) }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 186)
        .accessibilityHidden(true)
    }

    private func previewSheet(fill: Color, rotation: Double, x: CGFloat, y: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            )
            .frame(width: 290, height: 150)
            .rotationEffect(.degrees(rotation))
            .offset(x: x, y: y)
    }
}

#Preview("Empty") {
    WikiEmptyStateView(onCreate: {}, onLearn: {})
}
