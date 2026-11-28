import SwiftUI
import Textual

/// 一篇笔记：纸张底上的一张白卡。阅读与编辑分开，编辑是同一张卡进入可输入状态。
struct WikiNoteScreen: View {
    let model: WikiModel
    let path: String
    @Binding var navigation: [WikiRoute]

    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @State private var note: WikiNote?
    @State private var editing = false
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
                    ContentUnavailableView {
                        Label(String(localized: "Note not found"), systemImage: "doc.text")
                    } description: {
                        Text(message)
                    }
                    .padding(.top, 40)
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
        .task(id: path) { await load() }
        .onChange(of: shellTabVisible) { _, visible in
            guard visible else { return }
            Task { await load() }
        }
        .sheet(isPresented: $editing) {
            if let note {
                WikiEditorView(title: note.title, text: note.content) { text in
                    Task { await save(text, baseHash: note.sha256) }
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
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                WikiIconTile(
                    tone: WikiFolderStyle.tone(folder: note.folder, scheme: scheme),
                    size: 24
                )
                Text(note.folder.isEmpty ? String(localized: "Notes") : note.folder)
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text(note.modified.formatted(.relative(presentation: .named)))
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.secondary(scheme))
            }

            WikiMarkdownView(
                markdown: WikiLinkParser.strippingTitle(note.content, title: note.title)
            ) { target in
                open(target)
            }
            .font(WikiStyle.font(15))
            .tint(WikiStyle.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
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

    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                editing = true
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .disabled(note == nil)
            .accessibilityLabel(String(localized: "Edit"))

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

    private func save(_ content: String, baseHash: String) async {
        guard let saved = await model.save(path: path, content: content, baseHash: baseHash) else {
            errorText = model.errorMessage
            return
        }
        note = saved
        editing = false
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
            navigation.append(.note(summary.path))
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
    var onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var text: String

    init(title: String, text: String, onSave: @escaping (String) -> Void) {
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
                    .padding(.vertical, 12)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Save")) {
                        onSave(text)
                        dismiss()
                    }
                }
            }
        }
    }
}
