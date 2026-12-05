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
    /// Inline in the Wiki tab (first run): the host's navigation bar owns the
    /// leading slot, so this view draws no top bar of its own. It mirrors
    /// "setup is showing" here; the host swaps the drawer button for a back
    /// button while true and sets it false to go back to the intro.
    var inlineSetup: Binding<Bool>?
    var onCreated: (WikiVault) -> Void

    @Environment(AppState.self) private var appState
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
    @State private var root = WorkspaceFolderPath.defaultVaultRoot
    @State private var manualRootEditing = false
    /// True while `root` is the value the picker returned. A picked `~` path
    /// is still tied to the device it was picked on; a typed `~` path is not.
    @State private var rootFromPicker = false
    @State private var folderPicker: FolderPickerRequest?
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
        inlineSetup: Binding<Bool>? = nil,
        onCreated: @escaping (WikiVault) -> Void = { _ in }
    ) {
        self.inlineSetup = inlineSetup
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
                if canClose || (stage == .setup && inlineSetup == nil) {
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
        .sheet(item: $folderPicker) { request in
            WikiFolderPicker(
                connectorId: request.connectorId,
                deviceName: request.deviceName,
                deviceOS: request.deviceOS,
                initialPath: request.initialPath,
                isOnline: request.isOnline,
                service: request.service
            ) { path in
                // Picking only changes the path string the TextField accepts
                // (`~` form when the folder is under the device home); the
                // create call keeps its existing semantics.
                root = path
                rootFromPicker = true
                manualRootEditing = false
                focusedField = nil
                errorText = nil
                folderPicker = nil
                selectionTrigger += 1
            }
        }
        .onChange(of: connectorId) { oldValue, newValue in
            handleDeviceChange(from: oldValue, to: newValue)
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
        .onChange(of: stage, initial: true) { _, newStage in
            guard let inlineSetup else { return }
            let atSetup = newStage == .setup
            if inlineSetup.wrappedValue != atSetup { inlineSetup.wrappedValue = atSetup }
        }
        .onChange(of: inlineSetup?.wrappedValue ?? false) { _, atSetup in
            if !atSetup, stage == .setup { go(.intro) }
        }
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
            Group {
                if systemName == "xmark" {
                    // The shared sheet X, same artwork and 15.5 pt frame.
                    Image("anthropicon.x")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 15.5, height: 15.5)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: 14, weight: .semibold))
                }
            }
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
                if manualRootEditing {
                    HStack(spacing: 10) {
                        TextField(WorkspaceFolderPath.defaultVaultRoot, text: $root)
                            .font(WikiStyle.font(15.5))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .root)
                            .submitLabel(.done)
                            .onSubmit { manualRootEditing = false }
                        Button(String(localized: "Done")) {
                            manualRootEditing = false
                            focusedField = nil
                        }
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.blue(scheme))
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "完成手动输入"))
                    }
                } else {
                    HStack(spacing: 10) {
                        Button {
                            openFolderPicker()
                        } label: {
                            HStack(spacing: 6) {
                                Text(rootDisplayValue)
                                    .font(WikiStyle.font(15.5))
                                    .foregroundStyle(WikiStyle.ink(scheme))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Image(systemName: "folder")
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundStyle(WikiStyle.secondary(scheme))
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "文件夹路径：\(rootDisplayValue)"))
                        .accessibilityHint(String(localized: "打开文件夹选择器"))

                        Button(String(localized: "手动输入")) {
                            startManualRootEditing()
                        }
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.blue(scheme))
                        .buttonStyle(.plain)
                    }
                }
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

    /// The path row shows the effective string; a blank field falls back to
    /// the same default `WikiModel.addVault` (and the picker) uses.
    private var rootDisplayValue: String {
        let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? WorkspaceFolderPath.defaultVaultRoot : root
    }

    private func startManualRootEditing() {
        focusedField = nil
        manualRootEditing = true
        // The user takes over the field: whatever string they keep is their
        // own choice, so a device switch no longer treats it as picker output.
        rootFromPicker = false
        // The TextField exists only after the state flips; focus one turn later.
        Task { @MainActor in
            await Task.yield()
            focusedField = .root
        }
    }

    /// A device switch invalidates an absolute path (`/home/…`, `C:\…`) and
    /// any path the picker returned, even `~/…`: a picked `~` means *that*
    /// device's home, not the new one's. Paths the user typed themselves are
    /// kept. Clearing shows the default the picker will open at.
    private func handleDeviceChange(from oldValue: String?, to newValue: String?) {
        guard oldValue != nil, oldValue != newValue else { return }
        guard rootFromPicker || WorkspaceFolderPath.isDeviceSpecificPath(root) else { return }
        manualRootEditing = false
        focusedField = nil
        root = ""
        rootFromPicker = false
        errorText = String(localized: "已切换设备，请在新设备上重新选择文件夹。")
    }

    private func openFolderPicker() {
        guard let connectorId else {
            errorText = String(localized: "请先选择设备，再选择文件夹。")
            return
        }
        guard let service = appState.workspaceFilesService else {
            errorText = String(localized: "登录状态已失效，请重新登录后再选择文件夹。")
            return
        }
        let connector = connectors.first { $0.id == connectorId }
        folderPicker = FolderPickerRequest(
            connectorId: connectorId,
            deviceName: connector?.name ?? "",
            deviceOS: connector?.deviceOs,
            initialPath: root,
            isOnline: connector?.status == .online,
            service: service
        )
    }

    private struct FolderPickerRequest: Identifiable {
        let id = UUID()
        let connectorId: V2ConnectorID
        let deviceName: String
        let deviceOS: String?
        let initialPath: String
        let isOnline: Bool
        let service: V2WorkspaceFilesService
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
