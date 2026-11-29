import SwiftUI
import Textual

/// 一篇笔记：纸张底上的一张白卡。阅读与编辑分开，编辑是同一张卡进入可输入状态。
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
    @State private var editing = false
    @State private var didAutoEdit = false
    @State private var showsRename = false
    @State private var showsDelete = false
    @State private var renameTitle = ""
    @State private var missingTarget: String?
    @State private var errorText: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let note {
                    noteCard(note)
                } else if let message = model.errorMessage {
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
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                    .padding(.horizontal, 24)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.vertical, 14)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(note?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task(id: path) {
            await load()
            await autoEditIfNeeded()
        }
        .onChange(of: shellTabVisible) { _, visible in
            guard visible else { return }
            Task { await load() }
        }
        .safeAreaInset(edge: .bottom) {
            if note != nil {
                editBar
            }
        }
        .fullScreenCover(isPresented: $editing) {
            if let note {
                WikiEditorView(title: note.title, text: note.content) { text in
                    await save(text, baseHash: note.sha256)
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
        .alert(String(localized: "Could not save"), isPresented: errorBinding) {
            Button(String(localized: "OK"), role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - Content

    private func noteCard(_ note: WikiNote) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "folder")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(WikiStyle.text300(scheme).opacity(0.75))
                Text(note.folder.isEmpty ? "根目录" : note.folder)
                    .font(WikiStyle.mono(10.5))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(note.modified.formatted(.relative(presentation: .named)))
                    .font(WikiStyle.font(11))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
            }

            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
                .padding(.top, 12)

            WikiMarkdownView(
                markdown: WikiLinkParser.strippingTitle(note.content, title: note.title)
            ) { target in
                open(target)
            }
            .font(WikiStyle.font(15))
            .tint(WikiStyle.blue(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
        }
        .padding(20)
        .background { WikiPaperCard(scheme: scheme, grain: true) }
    }

    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    renameTitle = note?.title ?? ""
                    showsRename = true
                } label: {
                    Label(String(localized: "Rename"), systemImage: "pencil")
                }
                Button(role: .destructive) {
                    showsDelete = true
                } label: {
                    Label(String(localized: "Delete"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel(String(localized: "Note actions"))
        }
    }

    /// The page's one primary action, where the thumb already is. The nav
    /// bar's small pencil was easy to miss; renaming/deleting stay in the
    /// secondary menu.
    private var editBar: some View {
        HStack {
            Spacer(minLength: 0)
            Button {
                editing = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(String(localized: "Edit"))
                        .font(WikiStyle.font(14, weight: .medium))
                }
                .foregroundStyle(WikiStyle.prominentLabel(scheme))
                .padding(.horizontal, 22)
                .frame(height: 46)
                .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.45 : 0.16),
                    radius: 10,
                    x: 0,
                    y: 5
                )
            }
            .buttonStyle(WikiPressStyle())
            .accessibilityLabel(String(localized: "Edit"))
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.bottom, 10)
    }

    private var missingBinding: Binding<Bool> {
        Binding(get: { missingTarget != nil }, set: { if !$0 { missingTarget = nil } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    // MARK: - Actions

    private func load() async {
        note = await model.note(path: path)
    }

    private func autoEditIfNeeded() async {
        guard startsEditing, !didAutoEdit, note != nil else { return }
        // Let the push settle before presenting the editor cover.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled, note != nil else { return }
        didAutoEdit = true
        editing = true
    }

    /// Returns the error to show inside the editor, or nil when it saved.
    /// Dismissing before the write lands would have thrown the draft away.
    private func save(_ content: String, baseHash: String) async -> String? {
        guard let saved = await model.save(path: path, content: content, baseHash: baseHash) else {
            return model.errorMessage ?? String(localized: "Could not save")
        }
        note = saved
        errorText = nil
        return nil
    }

    private func rename() async {
        let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let newPath = await model.rename(path: path, to: title) else { return }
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
        if let match = model.resolveTarget(target) {
            navigation.append(.note(match.path))
        } else {
            missingTarget = target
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

// MARK: - Editor

struct WikiEditorView: View {
    let title: String
    let initialText: String
    /// Returns an error message when the write failed; nil means saved.
    var onSave: (String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var text: String
    @State private var saving = false
    @State private var saveError: String?
    @State private var showsDiscard = false
    @FocusState private var editorFocused: Bool

    init(title: String, text: String, onSave: @escaping (String) async -> String?) {
        self.title = title
        initialText = text
        self.onSave = onSave
        _text = State(initialValue: text)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                WikiStyle.background(scheme).ignoresSafeArea()

                TextEditor(text: $text)
                    .font(WikiStyle.font(15))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .scrollContentBackground(.hidden)
                    .padding(16)
                    .background { WikiPaperCard(scheme: scheme, ruled: false, grain: true) }
                    .padding(.horizontal, WikiStyle.inset)
                    .padding(.vertical, 12)
                    .focused($editorFocused)
                    .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) { actionBar }
            .alert(String(localized: "Could not save"), isPresented: saveErrorBinding) {
                Button(String(localized: "OK"), role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
            .alert("放弃这次修改？", isPresented: $showsDiscard) {
                Button("放弃", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            }
            .task {
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                editorFocused = true
            }
        }
    }

    /// Save sits above the keyboard, in thumb reach, and only closes the
    /// cover after the connector confirms the write.
    private var actionBar: some View {
        HStack(spacing: 14) {
            Button(String(localized: "Cancel")) {
                if text == initialText {
                    dismiss()
                } else {
                    showsDiscard = true
                }
            }
            .font(WikiStyle.font(15))
            .foregroundStyle(WikiStyle.secondary(scheme))
            .buttonStyle(.plain)
            .frame(minWidth: 64, minHeight: 46, alignment: .leading)
            .contentShape(.rect)
            .disabled(saving)

            Spacer(minLength: 8)

            Button(action: save) {
                ZStack {
                    Text(String(localized: "Save"))
                        .opacity(saving ? 0 : 1)
                    if saving {
                        ProgressView()
                            .tint(WikiStyle.prominentLabel(scheme))
                    }
                }
                .font(WikiStyle.font(15, weight: .medium))
                .foregroundStyle(WikiStyle.prominentLabel(scheme))
                .padding(.horizontal, 26)
                .frame(height: 46)
                .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
            }
            .buttonStyle(WikiPressStyle())
            .disabled(saving)
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(WikiStyle.background(scheme).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
        }
    }

    private var saveErrorBinding: Binding<Bool> {
        Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            let error = await onSave(text)
            saving = false
            if let error {
                saveError = error
            } else {
                dismiss()
            }
        }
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
