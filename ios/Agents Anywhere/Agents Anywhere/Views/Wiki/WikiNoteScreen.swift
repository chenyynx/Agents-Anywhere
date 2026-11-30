import SwiftUI
import Textual
import UIKit

/// 一篇笔记：整页铺纸，不再是一张浮在页面上的卡。
///
/// 阅读与编辑在同一个页面里切换：点正文直接进入源码编辑，没有单独的编辑
/// 按钮，也没有底部保存条；「完成」在导航栏，写入成功后才退出。
struct WikiNoteScreen: View {
    let model: WikiModel
    let path: String
    @Binding var navigation: [WikiRoute]
    /// Freshly created notes open straight into the editor: naming a note is
    /// already the decision to write it.
    var startsEditing = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @State private var note: WikiNote?
    /// The note exists in the cached list but its body was never mirrored,
    /// and the connector cannot be reached right now.
    @State private var offlineUnavailable = false
    @State private var properties: [WikiProperty] = []
    @State private var bodyMarkdown = ""
    @State private var loadErrorMessage: String?
    @State private var linkTapAt: Date?
    @State private var editing = false
    @State private var draft = ""
    @State private var didAutoEdit = false
    @State private var saving = false
    @State private var showsDiscard = false
    @State private var showsRename = false
    @State private var showsDelete = false
    @State private var renameTitle = ""
    @State private var missingTarget: String?
    @State private var errorText: String?
    /// Notes that link here, from the shared relationship-graph index.
    @State private var backlinks: [WikiGraphNode] = []
    /// A watched file changed while this page was in the editor: never replace
    /// the draft silently, show the banner instead.
    @State private var remoteUpdateNotice = false
    @State private var showsRemoteReload = false
    @FocusState private var editorFocused: Bool

    var body: some View {
        ZStack {
            WikiPaperPage(scheme: scheme)

            if let note {
                if editing {
                    editor
                } else {
                    reader(note)
                }
            } else if offlineUnavailable {
                offlineState
            } else if let message = loadErrorMessage {
                missingState(message)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if remoteUpdateNotice, editing {
                remoteUpdateBanner
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .navigationTitle(note?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(editing)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar { toolbar }
        .task(id: path) {
            remoteUpdateNotice = false
            await load()
            await autoEditIfNeeded()
            // A freshly created note opens straight into the editor; the
            // reader (and its backlinks) is not on screen yet.
            if !editing { await refreshBacklinks() }
        }
        .onChange(of: shellTabVisible) { _, visible in
            guard visible, !editing else { return }
            Task {
                await load()
                await refreshBacklinks()
            }
        }
        .onChange(of: model.realtimeRevision) { _, _ in
            guard note != nil, model.realtimeAffectsNote(path) else { return }
            if editing {
                withAnimation(.easeInOut(duration: 0.2)) { remoteUpdateNotice = true }
            } else {
                Task {
                    await load()
                    await refreshBacklinks()
                }
            }
        }
        .alert(String(localized: "Rename Note"), isPresented: $showsRename) {
            TextField(String(localized: "Title"), text: $renameTitle)
            Button(String(localized: "Rename")) {
                Task { await rename() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .alert(String(localized: "Delete this note"), isPresented: $showsDelete) {
            Button(String(localized: "Move to .trash"), role: .destructive) {
                Task { await deleteNote() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "The file moves to .trash inside the vault."))
        }
        .alert(String(localized: "Note not found"), isPresented: missingBinding) {
            Button(String(localized: "Create")) {
                Task { await createMissing() }
            }
            Button(String(localized: "Cancel"), role: .cancel) { missingTarget = nil }
        } message: {
            Text(missingTarget ?? "")
        }
        .alert("没成功", isPresented: errorBinding) {
            Button(String(localized: "OK"), role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .alert("放弃这次修改？", isPresented: $showsDiscard) {
            Button("放弃", role: .destructive) {
                draft = note?.content ?? ""
                remoteUpdateNotice = false
                editing = false
                editorFocused = false
            }
            Button("继续编辑", role: .cancel) {}
        }
    }

    // MARK: - Reader

    private func reader(_ note: WikiNote) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    metadataRow(note)

                    Rectangle()
                        .fill(WikiStyle.hairline(scheme))
                        .frame(height: 0.5)
                        .padding(.top, 12)

                    if !properties.isEmpty {
                        WikiPropertyBlock(properties: properties, scheme: scheme)
                            .padding(.top, 16)
                    }

                    WikiMarkdownView(markdown: bodyMarkdown) { target in
                        open(target)
                    }
                    .font(WikiStyle.font(15))
                    .tint(WikiStyle.blue(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 16)
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, backlinks.isEmpty ? 48 : 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                // Link taps are handled by Textual on its own UIKit layer;
                // simultaneous (not exclusive/high priority) leaves that
                // recognizer a chance to deliver, and open() records the link
                // tap so beginEditing backs off. Double-tap selection is still
                // a device-verification item for this gesture.
                .simultaneousGesture(TapGesture().onEnded { beginEditing() })
                .accessibilityAction(named: Text("编辑")) { beginEditing() }

                // Outside the tap-to-edit container on purpose: tapping a
                // backlink must push that note, not start an edit here.
                if !backlinks.isEmpty {
                    backlinksSection
                        .padding(.horizontal, 22)
                        .padding(.bottom, 48)
                }
            }
        }
        .refreshable {
            await load()
            await refreshBacklinks()
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// Linked mentions at the foot of the page, built from the same
    /// `fs.walk includeLinks` index as the relationship graph.
    private var backlinksSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)

            HStack(spacing: 6) {
                Text("链接到这里")
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                Text("\(backlinks.count) 篇")
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                Spacer(minLength: 8)
            }
            .padding(.top, 14)
            .padding(.bottom, 2)

            ForEach(backlinks) { node in
                Button {
                    navigation.append(.note(node.path))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.title)
                            .font(WikiStyle.font(14, weight: .medium))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .lineLimit(1)
                        Text(node.path)
                            .font(WikiStyle.mono(9.5))
                            .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)

                if node.id != backlinks.last?.id {
                    Rectangle()
                        .fill(WikiStyle.hairline(scheme))
                        .frame(height: 0.5)
                }
            }
        }
    }

    private func metadataRow(_ note: WikiNote) -> some View {
        HStack(spacing: 7) {
            AppSymbol("anthropicon.folder", size: 11)
                .foregroundStyle(WikiStyle.text300(scheme).opacity(0.75))
            Text(note.folder.isEmpty ? "根目录" : note.folder)
                .font(WikiStyle.mono(10.5))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .lineLimit(1)
            Spacer(minLength: 8)
            if note.isCached {
                Text(String(localized: "缓存副本 · 只读"))
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.amber(scheme))
                    .lineLimit(1)
            }
            Text(note.modified.formatted(.relative(presentation: .named)))
                .font(WikiStyle.font(11))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
        }
    }

    /// Shown only while editing: an external write must not replace a draft.
    /// The alert lives on this view (not the page) because SwiftUI only keeps
    /// one alert per view branch alive.
    private var remoteUpdateBanner: some View {
        HStack(spacing: 10) {
            Text("设备上的文件已更新")
                .font(WikiStyle.font(12, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("重新加载") { showsRemoteReload = true }
                .buttonStyle(.plain)
                .font(WikiStyle.font(12, weight: .medium))
                .foregroundStyle(WikiStyle.accent)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { remoteUpdateNotice = false }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(
            Capsule().fill(WikiStyle.card(scheme))
        )
        .overlay(
            Capsule().strokeBorder(
                scheme == .dark ? Color.white.opacity(0.14) : WikiStyle.cardBorder(scheme),
                lineWidth: 1 / UIScreen.main.scale
            )
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.40 : 0.07), radius: 8, x: 0, y: 3)
        .alert("文件已在设备上更新", isPresented: $showsRemoteReload) {
            Button("重新加载", role: .destructive) { reloadFromDevice() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("重新加载会放弃当前未保存的修改。")
        }
    }

    /// Leaves the editor without saving and paints the file's current body.
    private func reloadFromDevice() {
        draft = note?.content ?? ""
        editing = false
        editorFocused = false
        remoteUpdateNotice = false
        Task {
            await load()
            await refreshBacklinks()
        }
    }

    // MARK: - Editor

    private var editor: some View {
        TextEditor(text: $draft)
            .font(WikiStyle.font(15))
            .foregroundStyle(WikiStyle.ink(scheme))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .focused($editorFocused)
            .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if editing {
            ToolbarItem(placement: .topBarLeading) {
                Button("取消") {
                    requestCancel()
                }
                .disabled(saving)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    save()
                } label: {
                    Group {
                        if saving {
                            ProgressView()
                        } else {
                            Text("完成").fontWeight(.medium)
                        }
                    }
                }
                .disabled(saving)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        renameTitle = note?.title ?? ""
                        showsRename = true
                    } label: {
                        Label(String(localized: "Rename"), menuSymbol: "anthropicon.edit")
                    }
                    Button(role: .destructive) {
                        showsDelete = true
                    } label: {
                        Label(String(localized: "Delete"), menuSymbol: "anthropicon.trash", destructive: true)
                    }
                } label: {
                    AppSymbol("anthropicon.dotsHorizontal", size: 18)
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel(String(localized: "Note actions"))
            }
        }
    }

    // MARK: - Offline / missing states

    /// The note is still in the list but its body is unavailable: either the
    /// list itself is mirrored (offline) or this read failed while the list is
    /// fresh. Never claim the note is gone when it is only unreachable.
    private var offlineState: some View {
        let mirrored = model.isShowingCachedData
        let title = mirrored
            ? String(localized: "离线，这篇笔记还没缓存")
            : String(localized: "没加载出来")
        let detail = mirrored
            ? String(localized: "联网后会从设备上拉取。")
            : String(localized: "检查设备连接后重试。")
        return VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text(title)
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(detail)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button("重试") {
                Task {
                    await model.refresh()
                    await load()
                }
            }
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.blue(scheme))
            .underline()
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    private func missingState(_ message: String) -> some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("这篇笔记不在了")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(message)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button("重试") {
                Task { await load() }
            }
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.blue(scheme))
            .underline()
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    // MARK: - Bindings

    private var missingBinding: Binding<Bool> {
        Binding(get: { missingTarget != nil }, set: { if !$0 { missingTarget = nil } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    // MARK: - Actions

    private func load() async {
        // Never let a tab switch overwrite an edit in progress.
        guard !editing else { return }
        loadErrorMessage = nil

        // Paint the mirror copy first: a cold page should not wait on the
        // connector for a body that is already local. The network read below
        // replaces it with the newest text when it lands.
        if note == nil, let cached = await model.cachedNote(path: path) {
            guard !editing else { return }
            apply(cached)
        }

        if let loaded = await model.note(path: path) {
            // The user may have entered the editor while this read was in
            // flight. Replacing `note` then would swap the save's base hash
            // under the draft and silently overwrite the device-side change.
            guard !editing else { return }
            apply(loaded)
            loadErrorMessage = nil
            offlineUnavailable = false
        } else if note == nil {
            // The note is still listed but its body is unavailable (offline
            // copy or a failed read). Only an unlisted note counts as gone.
            if model.notes.contains(where: { $0.path == path }) {
                offlineUnavailable = true
                loadErrorMessage = nil
            } else {
                // Only the first load owns the missing state. A transient
                // failure while this page is already showing keeps the old
                // content and does not pop an alert on every tab return.
                offlineUnavailable = false
                loadErrorMessage = model.errorMessage ?? "检查设备连接后重试。"
            }
        }
    }

    private func refreshBacklinks() async {
        backlinks = await model.loadBacklinkNodes(for: path)
    }

    /// Parsing the YAML head and stripping the duplicate H1 happen once per
    /// loaded note, not on every body pass while this page sits offscreen.
    private func apply(_ note: WikiNote) {
        let parsed = WikiFrontmatter.parse(note.content)
        properties = parsed.properties
        bodyMarkdown = WikiLinkParser.strippingTitle(parsed.body, title: note.title)
        self.note = note
    }

    private func autoEditIfNeeded() async {
        guard startsEditing, !didAutoEdit, note != nil else { return }
        // Let the push settle before raising the keyboard.
        try? await Task.sleep(for: .milliseconds(320))
        guard !Task.isCancelled, note != nil else { return }
        didAutoEdit = true
        beginEditing()
    }

    private func beginEditing() {
        // Offline copies are read-only: saving still goes straight to the
        // connector, so opening the editor would only fail later.
        guard let note, !editing, !note.isCached else { return }
        // Textual handles link taps on a UIKit layer of its own. If a link
        // just opened, do not also turn the note underneath into an editor.
        if let linkTapAt, Date().timeIntervalSince(linkTapAt) < 0.6 { return }
        draft = note.content
        remoteUpdateNotice = false
        editing = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard editing else { return }
            editorFocused = true
        }
    }

    private func requestCancel() {
        remoteUpdateNotice = false
        guard let note else {
            editing = false
            return
        }
        if draft == note.content {
            editing = false
            editorFocused = false
        } else {
            showsDiscard = true
        }
    }

    private func save() {
        guard let note, !saving else { return }
        let content = draft
        saving = true
        Task {
            if let saved = await model.save(path: path, content: content, baseHash: note.sha256) {
                self.apply(saved)
                self.draft = saved.content
                self.remoteUpdateNotice = false
                self.editing = false
                self.editorFocused = false
                self.errorText = nil
            } else {
                self.errorText = model.errorMessage ?? "检查设备连接后重试。"
            }
            self.saving = false
        }
    }

    private func rename() async {
        guard !renameTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let newPath = await model.rename(path: path, to: renameTitle)
        else { return }
        navigation = Array(navigation.dropLast()) + [.note(newPath)]
    }

    private func deleteNote() async {
        await model.delete(path: path)
        if model.errorMessage == nil {
            if !navigation.isEmpty { navigation.removeLast() }
        } else {
            errorText = model.errorMessage
        }
    }

    private func createMissing() async {
        guard let target = missingTarget else { return }
        missingTarget = nil
        if let summary = await model.create(title: target) {
            navigation.append(.newNote(summary.path))
        }
    }

    private func open(_ target: String) {
        linkTapAt = Date()
        // A link tap may share the touch with the page's tap-to-edit gesture.
        // Undo the editor state if it started first; the pushed note is the
        // page the user asked for.
        if editing {
            editing = false
            editorFocused = false
        }
        if let match = model.resolveTarget(target) {
            navigation.append(.note(match.path))
        } else {
            missingTarget = target
        }
    }
}

// MARK: - Properties

/// Read-only rendering of the note's YAML head. Editing still shows the raw
/// file, so nothing is hidden from the source of truth.
struct WikiPropertyBlock: View {
    let properties: [WikiProperty]
    let scheme: ColorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("属性")
                .font(WikiStyle.mono(10))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .padding(.bottom, 1)

            ForEach(properties) { property in
                HStack(alignment: .top, spacing: 10) {
                    Text(property.key)
                        .font(WikiStyle.mono(10.5))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .frame(width: 66, alignment: .leading)
                    Text(property.value)
                        .font(WikiStyle.font(12.5))
                        .foregroundStyle(WikiStyle.ink(scheme).opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(WikiStyle.chip(scheme).opacity(scheme == .dark ? 0.5 : 0.65))
        }
    }
}

// MARK: - Markdown

struct WikiMarkdownView: View {
    let markdown: String
    var onOpen: (String) -> Void

    var body: some View {
        StructuredText(markdown: WikiLinkParser.rewriteMarkdown(markdown))
            .textual.textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                if let target = WikiLinkParser.target(from: url) {
                    onOpen(target)
                    return .handled
                }
                return .systemAction
            })
    }
}

// MARK: - New note

/// The blank page behind the toolbar's compose button and a folder's
/// long-press: name it, pick the folder, write the first lines, then one
/// write creates the file. Creation no longer drops a title on a read-only
/// page and asks for a second tap before writing can start.
struct WikiNewNoteScreen: View {
    let model: WikiModel
    let folder: String
    var onCreated: (WikiNoteSummary) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var title = ""
    @State private var bodyText = ""
    @State private var folderPath: String
    @State private var creating = false
    @State private var errorText: String?
    @State private var showsDiscard = false
    @FocusState private var focus: Field?

    private enum Field { case title, body }

    init(model: WikiModel, folder: String, onCreated: @escaping (WikiNoteSummary) -> Void) {
        self.model = model
        self.folder = folder
        self.onCreated = onCreated
        _folderPath = State(initialValue: folder)
    }

    private var folders: [String] {
        var paths = [""]
        for section in model.sections where !section.folder.isEmpty {
            if !paths.contains(section.folder) { paths.append(section.folder) }
        }
        if !paths.contains(folder) { paths.append(folder) }
        return paths
    }

    private var folderLabel: String {
        folderPath.isEmpty ? "根目录" : folderPath
    }

    private var canCreate: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                WikiStyle.background(scheme).ignoresSafeArea()
                card
                    .padding(.horizontal, WikiStyle.inset)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
            }
            .navigationTitle("新建笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        cancelTapped()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .disabled(creating)
                    .accessibilityLabel(String(localized: "Cancel"))
                }
            }
            .safeAreaInset(edge: .bottom) { createBar }
            .alert("放弃这篇笔记？", isPresented: $showsDiscard) {
                Button("放弃", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
            .alert("没能创建", isPresented: errorBinding) {
                Button(String(localized: "OK"), role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
            .task {
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                focus = .title
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            Menu {
                ForEach(folders, id: \.self) { path in
                    Button(path.isEmpty ? "根目录" : path) { folderPath = path }
                }
            } label: {
                HStack(spacing: 5) {
                    Text("新建到")
                        .font(WikiStyle.font(11))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                    Text(folderLabel)
                        .font(WikiStyle.font(11, weight: .medium))
                        .foregroundStyle(WikiStyle.ink(scheme).opacity(0.7))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.6))
                }
                .frame(height: 26)
                .contentShape(.rect)
            }

            TextField(String(localized: "Title"), text: $title)
                .font(WikiStyle.font(21, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
                .focused($focus, equals: .title)
                .submitLabel(.next)
                .onSubmit { focus = .body }
                .padding(.top, 6)
                .padding(.bottom, 14)

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $bodyText)
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .scrollContentBackground(.hidden)
                    .focused($focus, equals: .body)
                    .scrollDismissesKeyboard(.interactively)
                    .padding(.horizontal, -5)

                if bodyText.isEmpty {
                    Text("正文")
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.45))
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .padding(.top, 10)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { WikiPaperCard(scheme: scheme, ruled: false, grain: true) }
    }

    private var createBar: some View {
        WikiPrimaryButton(title: "创建", loading: creating, enabled: canCreate) {
            create()
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    private func cancelTapped() {
        if title.isEmpty && bodyText.isEmpty {
            dismiss()
        } else {
            showsDiscard = true
        }
    }

    private func create() {
        guard canCreate, !creating else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = "# \(trimmed)\n\n\(bodyText)"
        creating = true
        errorText = nil
        Task {
            if let summary = await model.create(
                title: trimmed,
                folder: folderPath,
                content: content
            ) {
                creating = false
                onCreated(summary)
            } else {
                creating = false
                errorText = model.errorMessage ?? "检查设备连接后重试。"
            }
        }
    }
}
