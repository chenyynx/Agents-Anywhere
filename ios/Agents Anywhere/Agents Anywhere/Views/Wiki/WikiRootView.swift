import SwiftUI

nonisolated enum WikiRoute: Hashable {
    case vaults
    case note(String)
    /// A note that was just created: open the editor as soon as the page loads.
    case newNote(String)
}

/// The folder a new note is being written into.
nonisolated struct WikiComposeTarget: Identifiable {
    let id = UUID()
    let folder: String
}

/// The Wiki tab. Lands on the current vault's note list; the vault list is a
/// pushed management page. First launch shows the guide once, then never again
/// (it stays reachable from the menu and the empty state).
struct WikiRootView: View {
    let onMenu: () -> Void
    /// Switches to Chat's new-session page with the kickoff draft.
    /// Returns false when the composer already holds a draft.
    let onStartSession: (String) -> Bool

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @AppStorage("aa.wiki.guide.seen") private var guideSeen = false
    @State private var model: WikiModel?
    @State private var path: [WikiRoute] = []
    @State private var showsFirstRun = false
    @State private var showsFlow = false
    @State private var flowAtSetup = false
    @State private var composeTarget: WikiComposeTarget?
    @State private var createdNotePath: String?
    @State private var createdNotice: String?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let model {
                    content(model)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .modifier(
                ChatPageToolbar(
                    title: model?.current?.name ?? String(localized: "Wiki"),
                    onMenu: onMenu,
                    titleAction: model?.current == nil ? nil : { path.append(.vaults) }
                )
            )
            .toolbar { toolbar }
            .navigationDestination(for: WikiRoute.self) { route in
                if let model {
                    switch route {
                    case .vaults:
                        WikiVaultListScreen(
                            model: model,
                            onCreate: { startFlow(atSetup: true) },
                            onLearn: { startFlow(atSetup: false) }
                        )
                    case .note(let notePath):
                        WikiNoteScreen(model: model, path: notePath, navigation: $path)
                    case .newNote(let notePath):
                        WikiNoteScreen(
                            model: model,
                            path: notePath,
                            navigation: $path,
                            startsEditing: true
                        )
                    }
                }
            }
        }
        .task { await prepare() }
        .sensoryFeedback(.selection, trigger: path.count)
        // M1 substitute for the realtime watcher: re-scan whenever the tab is
        // back in front, even if the first scan was cancelled by the create
        // flow's jump to Chat.
        .onChange(of: shellTabVisible) { _, visible in
            guard visible, let model else { return }
            model.updateClient(appState.makeWikiClient())
            Task { await model.refresh() }
        }
        .fullScreenCover(isPresented: $showsFlow) { flowCover }
        .fullScreenCover(item: $composeTarget, onDismiss: {
            // Push only after the composer has fully dismissed; a navigation
            // update inside a presented cover can be lost.
            guard let pending = createdNotePath else { return }
            self.createdNotePath = nil
            path.append(.note(pending))
        }) { target in
            if let model {
                WikiNewNoteScreen(model: model, folder: target.folder) { summary in
                    createdNotePath = summary.path
                    composeTarget = nil
                }
            }
        }
        .alert(String(localized: "Wiki created"), isPresented: createdNoticeBinding) {
            Button(String(localized: "OK"), role: .cancel) { createdNotice = nil }
        } message: {
            Text(createdNotice ?? "")
        }
    }

    // MARK: - Content

    @ViewBuilder private func content(_ model: WikiModel) -> some View {
        if showsFirstRun {
            WikiCreateFlowView(
                model: model,
                connectors: appState.connectors,
                startAtSetup: false,
                canClose: false,
                onCreated: handleCreated
            )
        } else if model.current == nil {
            WikiEmptyStateView(
                onCreate: { startFlow(atSetup: true) },
                onLearn: { startFlow(atSetup: false) }
            )
        } else {
            WikiNoteListScreen(
                model: model,
                path: $path,
                onCompose: { folder in
                    composeTarget = WikiComposeTarget(folder: folder)
                }
            )
        }
    }

    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            // Creation is the one action worth a direct button; vault
            // management lives one tap away behind the title.
            Button {
                composeTarget = WikiComposeTarget(folder: "")
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .disabled(model?.current == nil)
            .accessibilityLabel(String(localized: "New Note"))
        }
    }

    @ViewBuilder private var flowCover: some View {
        if let model {
            WikiCreateFlowView(
                model: model,
                connectors: appState.connectors,
                startAtSetup: flowAtSetup,
                canClose: true,
                onCreated: handleCreated
            )
        }
    }

    private var createdNoticeBinding: Binding<Bool> {
        Binding(get: { createdNotice != nil }, set: { if !$0 { createdNotice = nil } })
    }

    private func startFlow(atSetup: Bool) {
        flowAtSetup = atSetup
        showsFlow = true
    }

    /// 创建成功后跳新会话页；输入框已有草稿时不覆盖，留在 Wiki 里提示路径。
    private func handleCreated(_ vault: WikiVault) {
        showsFlow = false
        showsFirstRun = false
        if onStartSession(kickoff(for: vault)) { return }
        let message = "Wiki 已创建：\(vault.root)。输入框已有内容，草稿未改动。"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            createdNotice = message
        }
    }

    private func kickoff(for vault: WikiVault) -> String {
        switch WikiTemplate(rawValue: vault.template) ?? .notes {
        case .notes:
            return "我的 Wiki 建好了：\(vault.root)。里面放了收件箱、笔记和附件，先读使用说明和 AGENTS.md，然后帮我建第一篇笔记。"
        case .notesPersona:
            return "我的 Wiki 建好了：\(vault.root)。里面的「关于我」还是空的，请带我填：每次问两三个问题，确认后再写入；不想回答的直接跳过，留空就好。"
        case .knowledgeBase:
            return "我的 Wiki 建好了：\(vault.root)。里面已经分好 raw/ 和三类笔记，先读 AGENTS.md，然后问我最近在读什么，带我走一遍从素材到笔记的过程。"
        case .empty:
            return "我的 Wiki 建好了：\(vault.root)。先看一下目录结构，然后告诉我怎么开始。"
        }
    }

    // MARK: - Lifecycle

    private func prepare() async {
        let client = appState.makeWikiClient()
        if model == nil {
            model = WikiModel(client: client)
        } else {
            model?.updateClient(client)
        }
        if !guideSeen {
            showsFirstRun = true
            guideSeen = true
        }
        await model?.loadIfNeeded()
    }
}

// MARK: - Note list

/// The vault as one index sheet: a masthead, then folder sections and their
/// notes inside a single paper card. No per-folder white cards, no colored
/// icon tiles, no stat capsule.
struct WikiNoteListScreen: View {
    let model: WikiModel
    @Binding var path: [WikiRoute]
    /// Opens the blank note page in the given folder ("" is the vault root).
    var onCompose: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var renameTarget: WikiNoteSummary?
    @State private var renameDraft = ""
    @State private var showsRename = false
    @State private var deleteTarget: WikiNoteSummary?
    @State private var showsDelete = false
    @State private var actionError: String?

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .refreshable { await model.refresh() }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: String(localized: "Search notes")
        )
        .task {
            if !model.hasLoadedOnce {
                await model.refresh()
            }
        }
        .alert("重命名", isPresented: $showsRename) {
            TextField(String(localized: "Title"), text: $renameDraft)
            Button(String(localized: "Rename")) {
                guard let target = renameTarget else { return }
                let title = renameDraft
                renameTarget = nil
                Task { await rename(target, to: title) }
            }
            Button(String(localized: "Cancel"), role: .cancel) { renameTarget = nil }
        }
        .alert("移到废纸篓？", isPresented: $showsDelete) {
            Button(String(localized: "Delete"), role: .destructive) {
                guard let target = deleteTarget else { return }
                deleteTarget = nil
                Task { await delete(target) }
            }
            Button(String(localized: "Cancel"), role: .cancel) { deleteTarget = nil }
        } message: {
            Text("文件会移到库内的 .trash。")
        }
        .alert("没成功", isPresented: actionErrorBinding) {
            Button(String(localized: "OK"), role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    private var actionErrorBinding: Binding<Bool> {
        Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
    }

    @ViewBuilder private var content: some View {
        if model.isLoading && model.notes.isEmpty {
            loadingState
        } else if let message = model.errorMessage, model.notes.isEmpty {
            errorState(message)
        } else if model.hasLoadedOnce && model.notes.isEmpty {
            emptyState
        } else if searching {
            searchSheet
        } else if model.notes.isEmpty {
            loadingState
        } else {
            indexSheet
        }
    }

    // MARK: Sheet

    private var indexSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            masthead
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.top, 10)

            ForEach(Array(model.sections.enumerated()), id: \.element.id) { index, section in
                sectionHeader(section, isFirst: index == 0)
                ForEach(Array(section.notes.enumerated()), id: \.element.id) { noteIndex, note in
                    row(note)
                    if noteIndex < section.notes.count - 1 {
                        Rectangle()
                            .fill(WikiStyle.hairline(scheme))
                            .frame(height: 0.5)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .background { WikiPaperCard(scheme: scheme, ruled: false) }
    }

    private var masthead: some View {
        HStack(spacing: 6) {
            Text("\(model.notes.count) 篇").font(WikiStyle.mono(10.5))
            separatorDot
            Text("\(model.sections.count) 个文件夹").font(WikiStyle.mono(10.5))
            Spacer(minLength: 8)
            if model.errorMessage != nil {
                HStack(spacing: 4) {
                    Circle()
                        .fill(WikiStyle.amber(scheme))
                        .frame(width: 5, height: 5)
                    Text("同步没完成")
                    Button("重试") {
                        Task { await model.refresh() }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WikiStyle.blue(scheme))
                }
                .foregroundStyle(WikiStyle.amber(scheme))
            } else if model.hasLoadedOnce {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                    Text("已同步")
                }
                .foregroundStyle(WikiStyle.green(scheme))
            }
        }
        .font(WikiStyle.font(10.5, weight: .medium))
        .foregroundStyle(WikiStyle.secondary(scheme))
    }

    private var separatorDot: some View {
        Circle()
            .fill(WikiStyle.secondary(scheme).opacity(0.4))
            .frame(width: 3, height: 3)
    }

    private func sectionHeader(_ section: WikiSection, isFirst: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "folder")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WikiStyle.text300(scheme).opacity(0.75))
            Text(section.title)
                .font(WikiStyle.font(13, weight: .medium))
                .foregroundStyle(WikiStyle.header(scheme))
            Spacer(minLength: 8)
            Text("\(section.notes.count)")
                .font(WikiStyle.mono(10))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
        }
        .padding(.top, isFirst ? 14 : 20)
        .padding(.bottom, 2)
        .contentShape(.rect)
        // Long-press a folder to start a note directly inside it.
        .contextMenu {
            Button {
                composeAfterMenu(section.folder)
            } label: {
                Label(
                    section.folder.isEmpty
                        ? "在根目录新建笔记"
                        : "在「\(section.title)」里新建笔记",
                    systemImage: "square.and.pencil"
                )
            }
        }
    }

    private func row(_ note: WikiNoteSummary) -> some View {
        Button {
            path.append(.note(note.path))
        } label: {
            HStack(spacing: 10) {
                Text(note.title)
                    .font(WikiStyle.font(17))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(time(note.modified))
                    .font(WikiStyle.font(11.5))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.4))
            }
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
        .contextMenu {
            Button {
                composeAfterMenu(note.folder)
            } label: {
                Label(
                    note.folder.isEmpty
                        ? "在根目录新建笔记"
                        : "在「\(note.folder)」里新建笔记",
                    systemImage: "square.and.pencil"
                )
            }
            Button {
                requestRename(note)
            } label: {
                Label(String(localized: "Rename"), systemImage: "pencil")
            }
            Button(role: .destructive) {
                requestDelete(note)
            } label: {
                Label(String(localized: "Delete"), systemImage: "trash")
            }
        }
    }

    /// Context-menu actions run while the menu is still dismissing; give it a
    /// beat before presenting, or the cover/alert can be swallowed.
    private func composeAfterMenu(_ folder: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            onCompose(folder)
        }
    }

    private func requestRename(_ note: WikiNoteSummary) {
        renameTarget = note
        renameDraft = note.title
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            showsRename = true
        }
    }

    private func requestDelete(_ note: WikiNoteSummary) {
        deleteTarget = note
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            showsDelete = true
        }
    }

    private func rename(_ target: WikiNoteSummary, to draft: String) async {
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if await model.rename(path: target.path, to: title) == nil {
            actionError = model.errorMessage ?? "检查设备连接后重试。"
        }
    }

    private func delete(_ target: WikiNoteSummary) async {
        await model.delete(path: target.path)
        if let message = model.errorMessage {
            actionError = message
        }
    }

    private var searchSheet: some View {
        let results = model.search(query)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("搜索结果")
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text("\(results.count)")
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
            }
            .padding(.bottom, 4)

            if results.isEmpty {
                Text("没找到匹配的笔记")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .padding(.vertical, 20)
            } else {
                ForEach(Array(results.enumerated()), id: \.element.id) { index, note in
                    row(note)
                    if index < results.count - 1 {
                        Rectangle()
                            .fill(WikiStyle.hairline(scheme))
                            .frame(height: 0.5)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .background { WikiPaperCard(scheme: scheme, ruled: false) }
    }

    // MARK: States

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(WikiStyle.accent)
            Text("正在读取…")
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("没能读取这个库")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(message)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button("重试") {
                Task { await model.refresh() }
            }
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.blue(scheme))
            .underline()
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
        .padding(.horizontal, 24)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("这个库还是空的")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("新建一篇笔记，或让 Agent 写一篇。")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button {
                onCompose("")
            } label: {
                Text("新建笔记")
                    .font(WikiStyle.font(14, weight: .medium))
                    .foregroundStyle(WikiStyle.prominentLabel(scheme))
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
            }
            .buttonStyle(WikiPressStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }

    private func time(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }
}

// MARK: - Blank sheet mark

/// 一张带折角的空白纸：空态/错误态的小插画，替代彩色图标块。
struct WikiBlankSheetMark: View {
    let scheme: ColorScheme

    var body: some View {
        let shape = WikiSheetShape(fold: 18, corner: 14)
        ZStack(alignment: .topLeading) {
            shape
                .fill(WikiStyle.card(scheme))
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.30 : 0.06),
                    radius: 8,
                    x: 0,
                    y: 4
                )
            shape.strokeBorder(
                WikiStyle.cardBorder(scheme),
                lineWidth: 1 / UIScreen.main.scale
            )
            VStack(alignment: .leading, spacing: 7) {
                Capsule()
                    .fill(WikiStyle.inkLine(scheme))
                    .frame(width: 44, height: 3)
                Capsule()
                    .fill(WikiStyle.inkLine(scheme).opacity(0.55))
                    .frame(width: 56, height: 2)
                Capsule()
                    .fill(WikiStyle.accent.opacity(0.85))
                    .frame(width: 34, height: 2.5)
            }
            .padding(14)
        }
        .frame(width: 92, height: 116)
        .overlay(alignment: .topTrailing) {
            WikiFoldFlap(scheme: scheme, size: 18, edge: WikiStyle.hairline(scheme))
        }
        .accessibilityHidden(true)
    }
}
