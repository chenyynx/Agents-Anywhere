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
    @State private var connectorId: String?
    @State private var name = ""
    @State private var root = "~/AgentsAnywhere/wiki"
    @State private var creating = false
    @State private var errorText: String?
    @State private var selectionTrigger = 0
    @State private var createdTrigger = 0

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
                topBar

                Group {
                    if stage == .intro {
                        intro
                    } else {
                        setup
                    }
                }
                .id(stage)
                .opacity(contentVisible ? 1 : 0)
                .offset(y: contentVisible || reduceMotion ? 0 : 10)
                .allowsHitTesting(!creating)

                footer
            }
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
        .sensoryFeedback(.selection, trigger: selectionTrigger)
        .sensoryFeedback(.success, trigger: createdTrigger)
        .onAppear {
            if connectorId == nil { connectorId = connectors.first?.id }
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
        VStack(spacing: 0) {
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

            Spacer(minLength: 24)

            WikiOnboardingDemo()

            Spacer(minLength: 14)
        }
    }

    // MARK: Stage 2

    private var setup: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Text("创建 Wiki")
                    .font(WikiStyle.font(24, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("选择模板和位置")
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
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
        .frame(height: 184)
    }

    private func templateCard(_ option: WikiTemplate) -> some View {
        let selected = template == option
        let tone = WikiFolderStyle.tone(template: option, scheme: scheme)
        return Button {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.78)) {
                template = option
            }
            selectionTrigger += 1
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    WikiIconTile(tone: tone, size: 38)
                    Spacer(minLength: 8)
                    selectionMark(selected)
                }

                Text(option.structure)
                    .font(WikiStyle.font(16, weight: .semibold))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(2)

                Text(option.detail)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .lineSpacing(2)
                    .lineLimit(2)

                Spacer(minLength: 0)
            }
            .padding(18)
            .frame(width: 280, height: 176, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .fill(tone.soft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(
                        selected ? WikiStyle.accent : WikiStyle.hairline(scheme),
                        lineWidth: selected ? 1.5 : 0.5
                    )
            )
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
            content
                .scaleEffect(phase.isIdentity ? 1 : 0.94)
                .opacity(phase.isIdentity ? 1 : 0.6)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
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
            color: online ? WikiStyle.success(scheme) : WikiStyle.secondary(scheme),
            soft: online ? WikiStyle.greenSoft(scheme) : WikiStyle.chip(scheme)
        )
    }

    private var folderTone: WikiFolderTone {
        WikiFolderTone(icon: "folder", color: WikiStyle.blue(scheme), soft: WikiStyle.blueSoft(scheme))
    }

    private var nameTone: WikiFolderTone {
        WikiFolderTone(icon: "textformat", color: WikiStyle.secondary(scheme), soft: WikiStyle.chip(scheme))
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
    @State private var writer: Writer = .me
    @State private var typed = ""
    @State private var showsLink = false
    @State private var showsSync = false
    @State private var showsHint = true
    @State private var typingTask: Task<Void, Never>?
    @State private var syncPulse = 0

    private let mineLine = "周三前把方案发出去"
    private let agentLine = "已记录，并关联到项目 A"

    var body: some View {
        VStack(spacing: 14) {
            layeredCard

            HStack(spacing: 8) {
                chip("我写", selected: writer == .me) { choose(.me) }
                chip("Agent 写", selected: writer == .agent) { choose(.agent) }
            }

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

    /// 一张纸压在另一张纸上的静止帧：后面那张用 accent 的浅色，给整页一点颜色。
    private var layeredCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.accentSoft(scheme))
                .frame(width: 300, height: 164)
                .rotationEffect(.degrees(-3))
                .offset(x: -10, y: 10)

            card
        }
        .frame(height: 186)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(WikiStyle.accent)
                    .frame(width: 6, height: 6)
                Text("笔记")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                syncBadge
            }

            Text(mineLine)
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.ink(scheme))

            agentLineRow

            if showsLink {
                linkChip
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(width: 300, alignment: .topLeading)
        .frame(minHeight: 164, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.card(scheme))
                .shadow(color: AppTheme.controlShadow(scheme), radius: 12, x: 0, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
        )
    }

    private var agentLineRow: some View {
        ZStack(alignment: .topLeading) {
            Text(agentLine)
                .font(WikiStyle.font(15))
                .opacity(0)
                .accessibilityHidden(true)

            Text(typed.isEmpty ? " " : typed)
                .font(WikiStyle.font(15))
                .foregroundStyle(WikiStyle.accent)
        }
        .frame(height: 21, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var syncBadge: some View {
        if showsSync {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                Text("已同步")
                    .font(WikiStyle.font(11, weight: .medium))
            }
            .foregroundStyle(WikiStyle.success(scheme))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(WikiStyle.success(scheme).opacity(0.12)))
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
    }

    private var linkChip: some View {
        Text("[[项目 A]]")
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(WikiStyle.accentSoft(scheme)))
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(WikiStyle.font(13, weight: .medium))
                .foregroundStyle(selected ? WikiStyle.prominentLabel(scheme) : WikiStyle.text300(scheme))
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(
                    Capsule().fill(selected ? WikiStyle.prominentFill(scheme) : WikiStyle.chip(scheme))
                )
                .contentShape(.capsule)
        }
        .buttonStyle(WikiPressStyle())
        .frame(minHeight: 44)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ next: Writer) {
        guard next != writer else { return }
        showsHint = false
        typingTask?.cancel()

        if next == .agent {
            writer = .agent
            withAnimation(.easeOut(duration: 0.2)) {
                showsLink = false
                showsSync = false
            }
            runAgent()
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                writer = .me
                typed = ""
                showsLink = false
                showsSync = false
            }
        }
    }

    private func runAgent() {
        if reduceMotion {
            typed = agentLine
            withAnimation(.easeOut(duration: 0.2)) {
                showsLink = true
                showsSync = true
            }
            syncPulse += 1
            return
        }

        typed = ""
        typingTask = Task { @MainActor in
            for character in agentLine {
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { return }
                typed.append(character)
            }

            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                showsLink = true
            }

            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }

            withAnimation(.spring(response: 0.4, dampingFraction: 0.6)) {
                showsSync = true
            }
            syncPulse += 1
        }
    }
}

// MARK: - Empty state

struct WikiEmptyStateView: View {
    var onCreate: () -> Void
    var onLearn: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            WikiStyle.background(scheme).ignoresSafeArea()

            VStack(spacing: 14) {
                cardStack

                Text("还没有 Wiki")
                    .font(WikiStyle.font(26, weight: .semibold))
                    .tracking(-0.4)
                    .foregroundStyle(WikiStyle.ink(scheme))

                Text("写下想法和资料，Agent 也能读写")
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.secondary(scheme))

                WikiPrimaryButton(title: "创建 Wiki", action: onCreate)
                    .padding(.top, 8)

                WikiLearnLink(action: onLearn)
            }
            .padding(.horizontal, WikiStyle.inset)
            .frame(maxWidth: 430)
        }
    }

    /// 三张纸的静止叠放：整页唯一的手工细节，替代插画。
    private var cardStack: some View {
        ZStack {
            paper(width: 118, height: 82, fill: WikiStyle.blueSoft(scheme))
                .rotationEffect(.degrees(-7))
                .offset(x: -18, y: 7)
            paper(width: 118, height: 82, fill: WikiStyle.accentSoft(scheme))
                .rotationEffect(.degrees(5))
                .offset(x: 16, y: 3)
            paper(width: 118, height: 82, fill: WikiStyle.card(scheme))
                .overlay {
                    Image(systemName: "book.closed")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(WikiStyle.accent)
                }
                .offset(y: -4)
        }
        .frame(height: 112)
        .accessibilityHidden(true)
    }

    private func paper(width: CGFloat, height: CGFloat, fill: Color) -> some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(fill)
            .frame(width: width, height: height)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            )
            .shadow(color: AppTheme.controlShadow(scheme), radius: 8, x: 0, y: 3)
    }
}

#Preview("Empty") {
    WikiEmptyStateView(onCreate: {}, onLearn: {})
}
