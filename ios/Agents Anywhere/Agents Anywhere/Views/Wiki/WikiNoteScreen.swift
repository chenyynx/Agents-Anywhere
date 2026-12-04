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
    @State private var editorFocused = false
    @State private var editorController = WikiMarkdownEditorController()
    /// UTF-16 selection of the native editor; the toolbar and `[[` completion
    /// operate on this range.
    @State private var editorSelection = NSRange(location: 0, length: 0)
    /// The unfinished `[[query` under the caret, if any.
    @State private var linkContext: WikiMarkdownEditing.LinkContext?
    @State private var completionNotes: [WikiNoteSummary] = []
    @State private var creatingLinkNote = false
    @State private var completionError: String?
    /// Stale save: the sheet owns the three-way choice. `nil` means no sheet.
    @State private var conflict: WikiEditConflict?
    @State private var conflictError: String?
    @State private var resolvingConflict = false
    /// Inline save failure; the editor stays open and keeps the draft.
    @State private var saveErrorMessage: String?
    @State private var showsAttachmentPicker = false
    @State private var previewAttachment: WikiAttachmentSummary?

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
        .onChange(of: editorSelection) { _, _ in refreshLinkCompletion() }
        .onChange(of: draft) { _, _ in refreshLinkCompletion() }
        .sheet(item: $conflict) { current in
            WikiConflictSheet(
                conflict: current,
                isResolving: resolvingConflict,
                errorText: conflictError,
                onKeepMine: { keepMine() },
                onUseDevice: { useDeviceVersion() },
                onSaveCopy: { saveConflictCopy() },
                onCancel: { cancelConflict() }
            )
            .interactiveDismissDisabled(resolvingConflict)
        }
        .alert(String(localized: "Rename Note"), isPresented: $showsRename) {
            TextField(String(localized: "Title"), text: $renameTitle)
            Button(String(localized: "Rename")) {
                Task { await rename() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .popupHaptic(showsRename, .prompt)
        // Same words as the Wiki's other delete: the file goes to 最近删除
        // and can be restored, so the title names the note and asks.
        .alert(String(format: String(localized: "删除「%@」？"), note?.title ?? ""), isPresented: $showsDelete) {
            Button(String(localized: "移到最近删除"), role: .destructive) {
                Task { await deleteNote() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text("项目会移到「最近删除」，可以随时恢复。")
        }
        .popupHaptic(showsDelete)
        .alert(String(localized: "Note not found"), isPresented: missingBinding) {
            Button(String(localized: "Create")) {
                Task { await createMissing() }
            }
            Button(String(localized: "Cancel"), role: .cancel) { missingTarget = nil }
        } message: {
            Text(missingTarget ?? "")
        }
        .popupHaptic(missingTarget != nil, .prompt)
        .alert("没成功", isPresented: errorBinding) {
            Button(String(localized: "OK"), role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .alert("放弃这次修改？", isPresented: $showsDiscard) {
            Button("放弃", role: .destructive) {
                draft = note?.content ?? ""
                exitEditing()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .popupHaptic(showsDiscard)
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

                    WikiMarkdownView(
                        markdown: bodyMarkdown,
                        model: model,
                        notePath: path,
                        noteFolder: note.folder
                    ) { target in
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
        .sheet(item: $previewAttachment) { attachment in
            WikiFilePreviewSheet(model: model, path: attachment.path, name: attachment.name)
        }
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
        .popupHaptic(showsRemoteReload)
    }

    /// Leaves the editor without saving and paints the file's current body.
    private func reloadFromDevice() {
        draft = note?.content ?? ""
        exitEditing()
        Task {
            await load()
            await refreshBacklinks()
        }
    }

    // MARK: - Editor

    private var editor: some View {
        WikiMarkdownEditor(
            text: $draft,
            selection: $editorSelection,
            isEditable: !saving && conflict == nil,
            isFocused: editorFocused,
            controller: editorController,
            onFocusChange: { editorFocused = $0 },
            onNewline: { text, selection in
                WikiMarkdownEditing.newlineReplacement(text, selection: selection)
            }
        )
        .safeAreaInset(edge: .bottom, spacing: 0) { editorChrome }
        .sheet(isPresented: $showsAttachmentPicker) {
            WikiAttachmentPicker(model: model, folder: "附件") { markdown in
                insertAtSelection(markdown)
            }
        }
    }

    /// Keyboard chrome: `[[` completion (when active), save state, then the
    /// floating formatting capsule. The paper stays visible around it.
    private var editorChrome: some View {
        VStack(spacing: 6) {
            if let context = linkContext {
                WikiLinkCompletionPanel(
                    query: context.query,
                    notes: completionNotes,
                    isCreating: creatingLinkNote,
                    errorText: completionError,
                    onPick: { pickCompletion($0) },
                    onCreate: { Task { await createLinkNote() } },
                    onClose: { linkContext = nil }
                )
                .padding(.horizontal, 16)
            }
            if saving {
                editorStatus(String(localized: "正在保存…"), retry: nil)
            } else if let saveErrorMessage {
                editorStatus(
                    String(format: String(localized: "保存失败：%@"), saveErrorMessage),
                    retry: { save() }
                )
            }
            WikiEditorToolbar { command in
                handle(command)
            }
            .padding(.horizontal, 16)
            .disabled(saving || conflict != nil)
        }
        // Float above the keyboard instead of painting a full-width band
        // directly against it; the paper shows through the margins.
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(Color.clear)
    }

    private func editorStatus(_ text: String, retry: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            if saving {
                ProgressView().controlSize(.small)
            }
            Text(text)
                .font(WikiStyle.font(11))
                .foregroundStyle(saving ? WikiStyle.secondary(scheme) : WikiStyle.rose(scheme))
                .lineLimit(2)
            Spacer(minLength: 8)
            if let retry {
                Button(String(localized: "重试"), action: retry)
                    .buttonStyle(.plain)
                    .font(WikiStyle.font(12, weight: .medium))
                    .foregroundStyle(WikiStyle.blue(scheme))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if editing {
            ToolbarItem(placement: .topBarLeading) {
                Button("取消") {
                    requestCancel()
                }
                .disabled(saving || conflict != nil)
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
                .disabled(saving || conflict != nil)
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
        saveErrorMessage = nil
        conflict = nil
        conflictError = nil
        linkContext = nil
        completionNotes = []
        completionError = nil
        editorSelection = NSRange(location: (note.content as NSString).length, length: 0)
        editing = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard editing else { return }
            editorFocused = true
        }
    }

    private func requestCancel() {
        guard conflict == nil, !saving else { return }
        remoteUpdateNotice = false
        guard let note else {
            exitEditing()
            return
        }
        if draft == note.content {
            exitEditing()
        } else {
            showsDiscard = true
        }
    }

    private func save() {
        guard let note, !saving, conflict == nil else { return }
        // Nothing to write: completing a clean draft should not touch the
        // file or bump its sha.
        if draft == note.content {
            exitEditing()
            return
        }
        let content = draft
        saving = true
        saveErrorMessage = nil
        Task {
            let outcome = await model.saveOutcome(
                path: path,
                content: content,
                baseHash: note.sha256
            )
            self.saving = false
            switch outcome {
            case let .saved(saved):
                self.apply(saved)
                self.draft = saved.content
                self.exitEditing()
            case let .stale(device):
                // Keep the editor mounted behind the sheet; the draft is the
                // one the user just tried to save.
                self.conflict = WikiEditConflict(path: path, mine: content, device: device)
                self.conflictError = nil
                self.editorFocused = false
            case let .failed(message):
                self.saveErrorMessage = message
                self.editorFocused = true
            }
        }
    }

    // MARK: - Editor commands

    private func handle(_ command: WikiEditorCommand) {
        switch command {
        case .undo:
            editorController.undo()
        case .redo:
            editorController.redo()
        case let .heading(level):
            applyEdit(
                WikiMarkdownEditing.toggleHeading(
                    draft,
                    selection: editorSelection,
                    level: level
                )
            )
        case .bold:
            applyEdit(WikiMarkdownEditing.wrap(draft, selection: editorSelection, marker: "**"))
        case .italic:
            applyEdit(WikiMarkdownEditing.wrap(draft, selection: editorSelection, marker: "*"))
        case .bulletList:
            applyEdit(WikiMarkdownEditing.toggleBulletList(draft, selection: editorSelection))
        case .numberedList:
            applyEdit(WikiMarkdownEditing.toggleNumberedList(draft, selection: editorSelection))
        case .quote:
            applyEdit(WikiMarkdownEditing.toggleQuote(draft, selection: editorSelection))
        case .inlineCode:
            applyEdit(WikiMarkdownEditing.wrap(draft, selection: editorSelection, marker: "`"))
        case .codeBlock:
            applyEdit(WikiMarkdownEditing.insertCodeBlock(draft, selection: editorSelection))
        case .link:
            startLinkCompletion()
        case .attachment:
            showsAttachmentPicker = true
        case .dismissKeyboard:
            editorFocused = false
        }
    }

    private func applyEdit(_ replacement: WikiMarkdownEditing.Replacement) {
        draft = replacement.text
        editorSelection = replacement.selection
        refreshLinkCompletion()
    }

    /// The toolbar's link button has no target yet: insert `[[` (keeping any
    /// selection after it) and let the completion panel do the rest.
    private func startLinkCompletion() {
        let ns = draft as NSString
        let selection = clampedSelection(editorSelection, in: ns)
        let selected = ns.substring(with: selection)
        let insertion = "[[" + selected
        draft = ns.replacingCharacters(in: selection, with: insertion)
        editorSelection = NSRange(
            location: selection.location + (insertion as NSString).length,
            length: 0
        )
        refreshLinkCompletion()
    }

    private func refreshLinkCompletion() {
        guard editing, !saving, conflict == nil else {
            linkContext = nil
            completionNotes = []
            return
        }
        guard let context = WikiMarkdownEditing.linkContext(
            in: draft,
            cursor: editorSelection.location
        ) else {
            linkContext = nil
            completionNotes = []
            completionError = nil
            return
        }
        linkContext = context
        let needle = context.query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        completionNotes = Array(
            model.notes
                .filter { $0.path != path }
                .filter {
                    needle.isEmpty
                        || $0.title.lowercased().contains(needle)
                        || $0.path.lowercased().contains(needle)
                }
                .prefix(8)
        )
    }

    private func pickCompletion(_ target: WikiNoteSummary) {
        guard let context = linkContext else { return }
        let linkTarget = (target.path as NSString).deletingPathExtension
        let display = (linkTarget as NSString).lastPathComponent
        applyEdit(
            WikiMarkdownEditing.applyLink(
                draft,
                context: context,
                target: linkTarget,
                alias: target.title == display ? nil : target.title
            )
        )
        linkContext = nil
        completionNotes = []
        completionError = nil
        editorFocused = true
    }

    /// Create the note the completion panel offered, then insert its link.
    /// The context range is captured before the await: if the user moves the
    /// caret while the connector creates the file, the stale range must not
    /// rewrite the new text.
    private func createLinkNote() async {
        guard let context = linkContext, !creatingLinkNote else { return }
        let title = context.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        creatingLinkNote = true
        completionError = nil
        let captured = context.range
        let folder = note?.folder ?? ""
        if let summary = await model.create(title: title, folder: folder) {
            guard editing, let current = linkContext, current.range == captured else {
                creatingLinkNote = false
                return
            }
            let linkTarget = (summary.path as NSString).deletingPathExtension
            applyEdit(
                WikiMarkdownEditing.applyLink(
                    draft,
                    context: current,
                    target: linkTarget,
                    alias: summary.title
                )
            )
            linkContext = nil
            completionNotes = []
        } else {
            completionError = model.errorMessage ?? String(localized: "检查设备连接后重试。")
        }
        creatingLinkNote = false
    }

    private func insertAtSelection(_ markdown: String) {
        let ns = draft as NSString
        let selection = clampedSelection(editorSelection, in: ns)
        draft = ns.replacingCharacters(in: selection, with: markdown)
        editorSelection = NSRange(
            location: selection.location + (markdown as NSString).length,
            length: 0
        )
        editorFocused = true
    }

    private func clampedSelection(_ selection: NSRange, in text: NSString) -> NSRange {
        let location = min(max(selection.location, 0), text.length)
        let length = min(max(selection.length, 0), text.length - location)
        return NSRange(location: location, length: length)
    }

    private func exitEditing() {
        editing = false
        editorFocused = false
        linkContext = nil
        completionNotes = []
        completionError = nil
        saveErrorMessage = nil
        conflict = nil
        conflictError = nil
        resolvingConflict = false
        remoteUpdateNotice = false
    }

    // MARK: - Stale conflict

    private func keepMine() {
        guard let conflict, let device = conflict.device, !resolvingConflict else {
            conflictError = String(localized: "设备上的文件不在了。")
            return
        }
        let content = conflict.mine
        resolvingConflict = true
        conflictError = nil
        Task {
            let outcome = await model.saveOverDevice(
                path: path,
                content: content,
                baseHash: device.sha256
            )
            self.resolvingConflict = false
            switch outcome {
            case let .saved(saved):
                self.apply(saved)
                self.draft = saved.content
                self.exitEditing()
            case let .stale(device):
                // The device changed again while the sheet was open: keep the
                // sheet up with the newer copy instead of looping silently.
                self.conflict = WikiEditConflict(path: path, mine: content, device: device)
                self.conflictError = String(localized: "文件又变了，请重新选择。")
            case let .failed(message):
                self.conflictError = message
            }
        }
    }

    private func useDeviceVersion() {
        guard conflict != nil, !resolvingConflict else { return }
        resolvingConflict = true
        conflictError = nil
        Task {
            let device = await model.deviceNote(path: path)
            self.resolvingConflict = false
            guard let device else {
                self.conflictError = model.errorMessage ?? String(localized: "设备上的文件不在了。")
                return
            }
            self.apply(device)
            self.draft = device.content
            self.exitEditing()
        }
    }

    private func saveConflictCopy() {
        guard let conflict, let note, !resolvingConflict else { return }
        resolvingConflict = true
        conflictError = nil
        let copyTitle = String(format: String(localized: "%@（冲突副本）"), note.title)
        Task {
            guard let summary = await model.create(
                title: copyTitle,
                folder: note.folder,
                content: conflict.mine
            ) else {
                self.resolvingConflict = false
                self.conflictError = model.errorMessage ?? String(localized: "另存副本失败，请重试。")
                return
            }
            // The original returns to the device's version; the user's draft
            // lives on in the copy.
            if let device = await model.deviceNote(path: path) {
                self.apply(device)
                self.draft = device.content
            }
            self.exitEditing()
            self.navigation.append(.note(summary.path))
            Task { await self.load() }
        }
    }

    private func cancelConflict() {
        guard !resolvingConflict else { return }
        if conflict?.device == nil {
            // "放弃" on a missing device file: drop the draft and show the
            // page's current truth (missing/offline state).
            exitEditing()
            Task { await load() }
        } else {
            conflict = nil
            conflictError = nil
            editorFocused = true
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
        } else if let attachment = model.resolveAttachment(target) {
            previewAttachment = attachment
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
    let model: WikiModel
    let notePath: String
    let noteFolder: String
    var onOpen: (String) -> Void

    var body: some View {
        StructuredText(
            markdown: WikiLinkParser.rewriteMarkdown(markdown, notePath: notePath)
        )
        .textual.imageAttachmentLoader(WikiInlineImageLoader(noteFolder: noteFolder))
        .textual.textSelection(.enabled)
        .environment(model)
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
            .popupHaptic(showsDiscard)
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
