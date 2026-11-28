import SwiftUI
import UIKit

// Wiki 引导 + 创建：一条两步的流。
//
// 第 1 步是主张 + 交互演示（点「Agent 写」看 Agent 接话）；
// 第 2 步在同一容器里选模板和位置，进度点留在底部。
// 视觉按 swiftui-editorial-app-style：serif 标题、单一 accent、平面内容、玻璃主按钮。

// MARK: - Tokens

enum WikiGuideTheme {
    static let ink = dynamic(light: 0x141413, dark: 0xF2F2EE)
    static let body = dynamic(light: 0x3D3D3A, dark: 0xD0D0CB)
    static let muted = dynamic(light: 0x8A8A86, dark: 0x9A9A95)
    static let mutedStrong = dynamic(light: 0x6B6B67, dark: 0xB0B0AA)
    static let accent = dynamic(light: 0xC6624B, dark: 0xD9735C)
    static let backgroundTop = dynamic(light: 0xF9F9F9, dark: 0x121211)
    static let backgroundBottom = dynamic(light: 0xF3F3F3, dark: 0x0C0C0B)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x1E1E1C)
    static let successText = dynamic(light: 0x2E7D32, dark: 0x7BD88F)
    static let successBackground = dynamic(light: 0xDFF3DA, dark: 0x1F3A24)

    static let hairline = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor(hex: 0xE3E3E3)
    })

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }
}

enum WikiGuideFont {
    static let display = Font.system(size: 26, weight: .semibold, design: .serif)

    static func text(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - Chrome

struct WikiGuideBackground: View {
    var body: some View {
        LinearGradient(
            colors: [WikiGuideTheme.backgroundTop, WikiGuideTheme.backgroundBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

struct WikiGuidePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 主操作。加载时保留胶囊尺寸，只把文字换成进度圈；不可用时降低不透明度
/// 并关闭命中，不用 `.disabled`（会闪）。
struct WikiPrimaryButton: View {
    let title: String
    var loading: Bool = false
    var enabled: Bool = true
    let action: () -> Void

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
                        .tint(.white)
                }
            }
            .font(WikiGuideFont.text(17, weight: .medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(.capsule)
        }
        .buttonStyle(WikiGuidePressStyle())
        .glassEffect(.regular.tint(WikiGuideTheme.ink).interactive(), in: .capsule)
        .opacity(enabled ? 1 : 0.35)
        .allowsHitTesting(enabled && !loading)
    }
}

struct WikiLearnLink: View {
    let action: () -> Void

    var body: some View {
        Button("了解 Wiki", action: action)
            .font(WikiGuideFont.text(13))
            .foregroundStyle(WikiGuideTheme.mutedStrong)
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
            WikiGuideBackground()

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
                .offset(y: contentVisible || reduceMotion ? 0 : 8)
                .frame(maxHeight: .infinity)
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
                Button {
                    go(.intro)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WikiGuideTheme.ink)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(WikiGuidePressStyle())
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("返回")
                .allowsHitTesting(!creating)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }

            Spacer(minLength: 8)

            if canClose {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WikiGuideTheme.ink)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(WikiGuidePressStyle())
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("关闭")
                .allowsHitTesting(!creating)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            progress

            if stage == .setup, let errorText {
                Text(errorText)
                    .font(WikiGuideFont.text(12))
                    .foregroundStyle(WikiGuideTheme.mutedStrong)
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
                .font(WikiGuideFont.text(13))
                .foregroundStyle(WikiGuideTheme.mutedStrong)
                .buttonStyle(.plain)
                .frame(minHeight: 32)
            } else {
                Text("创建后，Agent 可以直接读写这个库。")
                    .font(WikiGuideFont.text(12))
                    .foregroundStyle(WikiGuideTheme.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(0..<2, id: \.self) { index in
                Capsule()
                    .fill(index <= stageIndex ? WikiGuideTheme.accent : WikiGuideTheme.ink.opacity(0.12))
                    .frame(width: 22, height: 3)
            }
        }
        .animation(.easeOut(duration: 0.25), value: stage)
        .padding(.bottom, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(stageIndex + 1) 步，共 2 步")
    }

    private var stageIndex: Int {
        stage == .intro ? 0 : 1
    }

    // MARK: Stage 1

    private var intro: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                Text("你的 Wiki")
                    .font(WikiGuideFont.display)
                    .tracking(-0.2)
                    .foregroundStyle(WikiGuideTheme.ink)

                Text("写下想法和资料，Agent 也能读懂、接着写。")
                    .font(WikiGuideFont.text(14.5))
                    .foregroundStyle(WikiGuideTheme.body)
                    .lineSpacing(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
            }
            .padding(.top, 6)

            Spacer(minLength: 28)

            WikiOnboardingDemo()

            Spacer(minLength: 16)
        }
    }

    // MARK: Stage 2

    private var setup: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text("创建 Wiki")
                    .font(WikiGuideFont.display)
                    .tracking(-0.2)
                    .foregroundStyle(WikiGuideTheme.ink)
                Text("选择模板和位置")
                    .font(WikiGuideFont.text(14.5))
                    .foregroundStyle(WikiGuideTheme.body)
            }
            .padding(.top, 6)

            ScrollView {
                VStack(spacing: 12) {
                    ForEach(WikiTemplate.allCases) { option in
                        templateCard(option)
                    }
                    locationCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func templateCard(_ option: WikiTemplate) -> some View {
        let selected = template == option
        return Button {
            template = option
            selectionTrigger += 1
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.structure)
                        .font(WikiGuideFont.text(15, weight: .medium))
                        .foregroundStyle(WikiGuideTheme.ink)
                    Text(option.detail)
                        .font(WikiGuideFont.text(13))
                        .foregroundStyle(WikiGuideTheme.mutedStrong)
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                selectionMark(selected)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(WikiGuideTheme.surface)
                    .shadow(color: Color.black.opacity(0.06), radius: 12, x: 0, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        selected ? WikiGuideTheme.accent : WikiGuideTheme.hairline,
                        lineWidth: selected ? 1.5 : 0.5
                    )
            )
            .contentShape(.rect)
        }
        .buttonStyle(WikiGuidePressStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectionMark(_ selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(selected ? WikiGuideTheme.accent : Color.clear)
                .frame(width: 22, height: 22)
            Circle()
                .strokeBorder(selected ? Color.clear : WikiGuideTheme.hairline, lineWidth: 1)
                .frame(width: 22, height: 22)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: selected)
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
                    showsChevron: true
                )
            }
            .buttonStyle(.plain)

            hairline

            VStack(alignment: .leading, spacing: 4) {
                Text("文件夹")
                    .font(WikiGuideFont.text(11))
                    .foregroundStyle(WikiGuideTheme.muted)
                TextField("~/AgentsAnywhere/wiki", text: $root)
                    .font(WikiGuideFont.text(15))
                    .foregroundStyle(WikiGuideTheme.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)

            hairline

            VStack(alignment: .leading, spacing: 4) {
                Text("名称")
                    .font(WikiGuideFont.text(11))
                    .foregroundStyle(WikiGuideTheme.muted)
                TextField("我的 Wiki", text: $name)
                    .font(WikiGuideFont.text(15))
                    .foregroundStyle(WikiGuideTheme.ink)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(WikiGuideTheme.surface)
                .shadow(color: Color.black.opacity(0.07), radius: 14, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(WikiGuideTheme.hairline, lineWidth: 0.5)
        )
    }

    private func locationRow(label: String, value: String, showsChevron: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(WikiGuideFont.text(11))
                    .foregroundStyle(WikiGuideTheme.muted)
                Text(value)
                    .font(WikiGuideFont.text(15))
                    .foregroundStyle(WikiGuideTheme.ink)
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WikiGuideTheme.muted)
            }
        }
        .padding(16)
        .contentShape(.rect)
    }

    private var hairline: some View {
        Rectangle()
            .fill(WikiGuideTheme.hairline)
            .frame(height: 0.5)
            .padding(.leading, 16)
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

        withAnimation(.easeOut(duration: 0.2)) { contentVisible = false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { stage = next }
            withAnimation(.easeOut(duration: 0.35)) { contentVisible = true }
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
            card

            HStack(spacing: 8) {
                chip("我写", selected: writer == .me) { choose(.me) }
                chip("Agent 写", selected: writer == .agent) { choose(.agent) }
            }

            Text("点「Agent 写」看看")
                .font(WikiGuideFont.text(12))
                .foregroundStyle(WikiGuideTheme.muted)
                .opacity(showsHint ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: showsHint)
        }
        .sensoryFeedback(.selection, trigger: writer)
        .sensoryFeedback(.success, trigger: syncPulse)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("示例笔记：你写下“周三前把方案发出去”，Agent 补充“已记录，并关联到项目 A”，并显示已同步。")
        .onDisappear { typingTask?.cancel() }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text("笔记")
                    .font(WikiGuideFont.text(11))
                    .foregroundStyle(WikiGuideTheme.muted)
                Spacer(minLength: 8)
                syncBadge
            }

            Text(mineLine)
                .font(WikiGuideFont.text(15))
                .foregroundStyle(WikiGuideTheme.ink)

            agentLineRow

            if showsLink {
                linkChip
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 290, alignment: .topLeading)
        .frame(minHeight: 168, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(WikiGuideTheme.surface)
                .shadow(color: Color.black.opacity(0.07), radius: 14, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(WikiGuideTheme.hairline, lineWidth: 0.5)
        )
    }

    /// 第二行始终占位，避免切换时卡片高度跳动。
    private var agentLineRow: some View {
        ZStack(alignment: .topLeading) {
            Text(agentLine)
                .font(WikiGuideFont.text(15))
                .opacity(0)
                .accessibilityHidden(true)

            Text(typed.isEmpty ? " " : typed)
                .font(WikiGuideFont.text(15))
                .foregroundStyle(WikiGuideTheme.accent)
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
                    .font(WikiGuideFont.text(11, weight: .medium))
            }
            .foregroundStyle(WikiGuideTheme.successText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(WikiGuideTheme.successBackground))
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
    }

    private var linkChip: some View {
        Text("[[项目 A]]")
            .font(WikiGuideFont.text(13))
            .foregroundStyle(WikiGuideTheme.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(WikiGuideTheme.surface))
            .overlay(Capsule().strokeBorder(WikiGuideTheme.hairline, lineWidth: 0.5))
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(WikiGuideFont.text(13, weight: .medium))
                .foregroundStyle(selected ? Color.white : WikiGuideTheme.body)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(Capsule().fill(selected ? WikiGuideTheme.ink : WikiGuideTheme.surface))
                .overlay(
                    Capsule().strokeBorder(
                        selected ? Color.clear : WikiGuideTheme.hairline,
                        lineWidth: 0.5
                    )
                )
                .contentShape(.capsule)
        }
        .buttonStyle(WikiGuidePressStyle())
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

// MARK: - Empty state (after the guide has been seen)

struct WikiEmptyStateView: View {
    var onCreate: () -> Void
    var onLearn: () -> Void

    var body: some View {
        ZStack {
            WikiGuideBackground()

            VStack(spacing: 12) {
                Image(systemName: "book.closed")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(WikiGuideTheme.muted)

                Text("还没有 Wiki")
                    .font(WikiGuideFont.text(17, weight: .medium))
                    .foregroundStyle(WikiGuideTheme.ink)

                Text("创建后，Agent 也能读写")
                    .font(WikiGuideFont.text(14))
                    .foregroundStyle(WikiGuideTheme.muted)

                WikiPrimaryButton(title: "创建 Wiki", action: onCreate)
                    .padding(.top, 10)

                WikiLearnLink(action: onLearn)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 430)
        }
    }
}

// MARK: - Preview

#Preview("Empty") {
    WikiEmptyStateView(onCreate: {}, onLearn: {})
}
