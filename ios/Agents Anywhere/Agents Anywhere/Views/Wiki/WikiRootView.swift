import SwiftUI

nonisolated enum WikiRoute: Hashable {
    case vaults
    case note(String)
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
    @State private var showsNewNote = false
    @State private var newNoteTitle = ""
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
                    onMenu: onMenu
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
                    }
                }
            }
        }
        .task { await prepare() }
        // M1 substitute for the realtime watcher: re-scan when the user comes
        // back to the tab, so an agent-written note shows up without relaunch.
        .onChange(of: shellTabVisible) { _, visible in
            guard visible, let model else { return }
            model.updateClient(appState.makeWikiClient())
            guard model.hasLoadedOnce else { return }
            Task { await model.refresh() }
        }
        .fullScreenCover(isPresented: $showsFlow) { flowCover }
        .alert(String(localized: "New Note"), isPresented: $showsNewNote) {
            TextField(String(localized: "Title"), text: $newNoteTitle)
            Button(String(localized: "Create")) {
                let title = newNoteTitle
                newNoteTitle = ""
                Task {
                    if let summary = await model?.create(title: title) {
                        path.append(.note(summary.path))
                    }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) { newNoteTitle = "" }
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
            WikiNoteListScreen(model: model, path: $path)
        }
    }

    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    path.append(.vaults)
                } label: {
                    Label(String(localized: "Wiki Vaults"), systemImage: "books.vertical")
                }
                Button {
                    showsNewNote = true
                } label: {
                    Label(String(localized: "New Note"), systemImage: "square.and.pencil")
                }
                .disabled(model?.current == nil)
                Button {
                    startFlow(atSetup: true)
                } label: {
                    Label(String(localized: "New Wiki Vault"), systemImage: "plus")
                }
                Button {
                    startFlow(atSetup: false)
                } label: {
                    Label(String(localized: "Learn About Wiki"), systemImage: "questionmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel(String(localized: "Wiki actions"))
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
            return "我的 Wiki 建好了：\(vault.root)。里面是 raw/ 和三类笔记的空骨架，先读 AGENTS.md，然后问我最近在看什么，带我走一遍从素材到笔记的流程。"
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

/// 纸张式列表：每个文件夹一张白卡，卡片内是 52pt 行；不是设备页那种逐行卡片。
struct WikiNoteListScreen: View {
    let model: WikiModel
    @Binding var path: [WikiRoute]

    @Environment(\.colorScheme) private var scheme
    @State private var query = ""

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if model.isLoading && model.notes.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if model.notes.isEmpty {
                    emptyState
                } else if searching {
                    section(title: String(localized: "Search results"), notes: model.search(query))
                } else {
                    statChips
                    ForEach(model.sections) { section in
                        self.section(title: section.title, notes: section.notes)
                    }
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .refreshable { await model.refresh() }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: String(localized: "Search notes")
        )
        .overlay(alignment: .top) {
            if let message = model.errorMessage {
                Text(message)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(WikiStyle.card(scheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
                    )
                    .padding(.horizontal, WikiStyle.inset)
                    .padding(.top, 6)
            }
        }
    }

    private var statChips: some View {
        HStack(spacing: 8) {
            statChip(
                text: "\(model.notes.count) 篇笔记",
                icon: "doc.text",
                color: WikiStyle.blue(scheme),
                soft: WikiStyle.blueSoft(scheme)
            )
            statChip(
                text: "\(model.sections.count) 个文件夹",
                icon: "folder",
                color: WikiStyle.accent,
                soft: WikiStyle.accentSoft(scheme)
            )
            if model.hasLoadedOnce && model.errorMessage == nil {
                statChip(
                    text: "已同步",
                    icon: "checkmark",
                    color: WikiStyle.success(scheme),
                    soft: WikiStyle.greenSoft(scheme)
                )
            }
            Spacer(minLength: 0)
        }
    }

    private func statChip(
        text: String,
        icon: String,
        color: Color,
        soft: Color
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(WikiStyle.font(12, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(soft))
    }

    private func section(title: String, notes: [WikiNoteSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                WikiIconTile(
                    tone: WikiFolderStyle.tone(folder: title, scheme: scheme),
                    size: 24
                )
                Text(title)
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text("\(notes.count)")
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }
            .padding(.leading, 2)

            VStack(spacing: 0) {
                ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                    row(note)
                    if index < notes.count - 1 {
                        Rectangle()
                            .fill(WikiStyle.hairline(scheme))
                            .frame(height: 0.5)
                            .padding(.leading, WikiStyle.inset)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .fill(WikiStyle.card(scheme))
                    .shadow(color: AppTheme.controlShadow(scheme), radius: 10, x: 0, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(WikiStyle.hairline(scheme), lineWidth: 0.5)
            )
        }
    }

    private func row(_ note: WikiNoteSummary) -> some View {
        Button {
            path.append(.note(note.path))
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(note.title)
                        .font(WikiStyle.font(17))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(1)
                    Text(note.folder.isEmpty ? time(note.modified) : "\(note.folder) · \(time(note.modified))")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.5))
            }
            .padding(.horizontal, WikiStyle.inset)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            WikiIconTile(
                tone: WikiFolderTone(
                    icon: "doc.text",
                    color: WikiStyle.accent,
                    soft: WikiStyle.accentSoft(scheme)
                ),
                size: 46
            )
            Text(String(localized: "No notes yet"))
                .font(WikiStyle.font(17, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
            Text(String(localized: "Create a note, or ask the Agent to write one."))
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 70)
    }

    private func time(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }
}
