import SwiftUI
import Textual

/// The vault home: one folder card per top-level domain, then the notes that
/// live at the vault root ("散页"). Nothing below this level is a card — the
/// domain page is a flat tree on one sheet.
struct WikiHomeScreen: View {
    let model: WikiModel
    @Binding var path: [WikiRoute]
    var onCompose: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    @State private var query = ""

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if model.isLoading && model.notes.isEmpty {
                    loadingState
                } else if let message = model.scanErrorMessage, model.notes.isEmpty {
                    errorState(message)
                } else if model.hasLoadedOnce && model.notes.isEmpty {
                    emptyState
                } else if searching {
                    searchSheet
                } else {
                    indexContent
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 8)
            .padding(.bottom, 100)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .refreshable { await model.refresh() }
        .task(id: previewKey) {
            await model.loadPreviews(for: model.looseNotes)
        }
        .onChange(of: shellTabVisible) { _, visible in
            guard visible else { return }
            Task { await model.loadPreviews(for: model.looseNotes) }
        }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: String(localized: "搜索笔记")
        )
    }

    // MARK: - Index

    private var previewKey: String {
        model.looseNotes
            .map { "\($0.path)#\($0.modified.timeIntervalSince1970)" }
            .joined(separator: "|")
    }

    private var indexContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 24),
                    GridItem(.flexible(), spacing: 24)
                ],
                alignment: .leading,
                spacing: 14
            ) {
                ForEach(model.domainNodes) { node in
                    WikiDomainCard(
                        node: node,
                        scheme: scheme,
                        action: { path.append(.domain(node.path)) },
                        onCompose: onCompose
                    )
                }
            }

            if !model.looseNotes.isEmpty {
                looseSection
            }

            WikiCountsFooter(model: model)
        }
        // Match the column gap to the outer gutters: the old 28/12 pair read
        // as a narrow middle between wide sides.
        .padding(.horizontal, 8)
    }

    private var looseSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("散页")
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text("\(model.looseNotes.count)")
                    .font(WikiStyle.font(10.5, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 24),
                    GridItem(.flexible(), spacing: 24)
                ],
                alignment: .leading,
                spacing: 14
            ) {
                ForEach(model.looseNotes) { note in
                    WikiLooseNoteCard(
                        note: note,
                        preview: model.preview(for: note.path),
                        scheme: scheme
                    ) {
                        path.append(.note(note.path))
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Search

    private var searchResults: [WikiNoteSummary] {
        model.sortOrder.notes(model.search(query))
    }

    private var searchSheet: some View {
        let results = searchResults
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
            .padding(.bottom, 6)

            if results.isEmpty {
                Text("没找到匹配的笔记")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .padding(.vertical, 20)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, note in
                        Button {
                            path.append(.note(note.path))
                        } label: {
                            searchRow(note)
                        }
                        .buttonStyle(WikiPressStyle())
                        if index < results.count - 1 {
                            Rectangle()
                                .fill(WikiStyle.hairline(scheme))
                                .frame(height: 0.5)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
    }

    private func searchRow(_ note: WikiNoteSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title)
                    .font(WikiStyle.font(16))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Text(note.folder.isEmpty ? "根目录" : note.folder)
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(note.modified.formatted(.relative(presentation: .named)))
                .font(WikiStyle.font(11.5))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
            AppSymbol("anthropicon.caretRight", size: 11)
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.45))
        }
        .frame(minHeight: 52)
        .contentShape(.rect)
    }

    // MARK: - States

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
}

// MARK: - Domain card

/// One top-level folder as a rounded square on the desk's paper surface. The
/// outer silhouette stays square; the folder identity is the official folder
/// glyph, the warm paper tone and the count, not an external tab.
struct WikiDomainCard: View {
    let node: WikiTreeNode
    let scheme: ColorScheme
    let action: () -> Void
    /// Long-press "new note in this folder". The home delays before presenting
    /// the composer, like the folder rows' context menus.
    let onCompose: (String) -> Void

    private var previews: [String] {
        if !node.notes.isEmpty {
            return node.notes.prefix(2).map(\.title)
        }
        return node.children.prefix(2).map(\.name)
    }

    private var meta: String {
        guard node.noteCount > 0 else { return "空" }
        var parts: [String] = []
        if node.folderCount > 0 {
            parts.append("\(node.folderCount) 个文件夹")
        }
        parts.append(node.latestModified.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Text("\(node.noteCount) 篇")
                            .font(WikiStyle.font(11, weight: .medium))
                            .foregroundStyle(WikiStyle.ink(scheme))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(WikiStyle.card(scheme)))
                            .overlay {
                                Capsule()
                                    .strokeBorder(
                                        WikiStyle.cardBorder(scheme),
                                        lineWidth: 1 / UIScreen.main.scale
                                    )
                            }
                            .accessibilityHidden(true)

                        Spacer(minLength: 0)
                    }

                    Spacer(minLength: 6)

                    if !previews.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(previews.indices, id: \.self) { index in
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(WikiStyle.secondary(scheme).opacity(0.35))
                                        .frame(width: 2.5, height: 2.5)
                                    Text(previews[index])
                                        .font(WikiStyle.font(10.5))
                                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.78))
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    Text(node.name)
                        .font(WikiStyle.font(16, weight: .medium))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(meta)
                        .font(WikiStyle.font(10.5))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                .padding(14)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            .aspectRatio(1, contentMode: .fit)
            .background {
                WikiPaperCard(
                    scheme: scheme,
                    ruled: false,
                    grain: false,
                    ambientShadow: false
                )
            }
            .contentShape(RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(WikiFolderPressStyle())
        .contextMenu {
            Button {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    onCompose(node.path)
                }
            } label: {
                Label("在「\(node.name)」里新建笔记", menuSymbol: "anthropicon.fileAdd")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text(node.noteCount == 0 ? "\(node.name)，空" : "\(node.name)，\(node.noteCount) 篇")
        )
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Loose notes

/// Root-level notes are loose sheets, not folders: a wide paper card with one
/// compact row per note. They sit at the same level as the domain cards.
/// A root note as the same square paper card as a domain, with a content
/// preview in the middle and the title/time in the domain card's positions.
struct WikiLooseNoteCard: View {
    let note: WikiNoteSummary
    let preview: String?
    let scheme: ColorScheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    previewWell

                    Spacer(minLength: 6)

                    Text(note.title)
                        .font(WikiStyle.font(16, weight: .medium))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(note.modified.formatted(.relative(presentation: .named)))
                        .font(WikiStyle.font(10.5))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                .padding(14)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous))
            .background {
                WikiPaperCard(
                    scheme: scheme,
                    ruled: false,
                    grain: false,
                    ambientShadow: false
                )
            }
            .contentShape(RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(WikiFolderPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text("\(note.title)，\(note.modified.formatted(.relative(presentation: .named)))")
        )
        .accessibilityAddTraits(.isButton)
    }

    /// The reference's document-card treatment: a neutral preview well holding
    /// a white mini page with the note's opening markdown, clipped and faded.
    private var previewWell: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(WikiStyle.background(scheme))
            miniPage
                .padding(5)
        }
        .frame(height: 70)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var miniPage: some View {
        let shape = WikiSheetShape(fold: 7, corner: 6)

        return ZStack(alignment: .topLeading) {
            shape
                .fill(WikiStyle.card(scheme))
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.30 : 0.06),
                    radius: 2,
                    x: 0,
                    y: 1
                )
            shape
                .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 0.5)

            Group {
                if let preview, !preview.isEmpty {
                    StructuredText(markdown: WikiLinkParser.rewriteMarkdown(preview))
                        .font(.system(size: 5.5))
                        .foregroundStyle(WikiStyle.ink(scheme).opacity(0.65))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(0..<6, id: \.self) { index in
                            Capsule()
                                .fill(WikiStyle.ink(scheme).opacity(0.10))
                                .frame(
                                    width: index == 0 ? 44 : CGFloat(58 + (index % 3) * 6),
                                    height: 2.5
                                )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(7)
            .clipShape(shape)
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [WikiStyle.card(scheme).opacity(0), WikiStyle.card(scheme)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 14)
                .allowsHitTesting(false)
            }
        }
        .clipShape(shape)
        .overlay(alignment: .topTrailing) {
            WikiFoldFlap(scheme: scheme, size: 7, edge: WikiStyle.hairline(scheme))
        }
    }

}

// MARK: - Counts footer

/// Page-level counts, centred below the cards. Sync state lives in the title
/// cloud instead of repeating a text row here.
struct WikiCountsFooter: View {
    let model: WikiModel

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Text("\(model.notes.count) 篇 · \(model.folderTotal) 个文件夹")
                .foregroundStyle(WikiStyle.secondary(scheme))

            if model.scanErrorMessage != nil {
                Button("同步没完成") {
                    Task { await model.refresh() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(WikiStyle.amber(scheme))
            }
        }
        .font(WikiStyle.font(10.5))
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
        .padding(.bottom, 6)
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
