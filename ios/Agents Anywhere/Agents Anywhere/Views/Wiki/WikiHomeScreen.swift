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
    @State private var deleteTarget: WikiDeleteTarget?
    @State private var nameAction: WikiNameAction?
    @State private var moveTarget: WikiMoveTarget?
    @State private var previewTarget: WikiPreviewTarget?
    @State private var sharedFile: WorkspaceDownloadedFile?
    @State private var shareError: String?
    @State private var moveError: String?

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Loading / error / empty own the whole content area: centred between the
    /// search bar and the tab bar, not pinned under the top with a padding.
    private enum Placeholder {
        case loading
        case error(String)
        case empty
    }

    private var placeholder: Placeholder? {
        let hasRootFiles = !model.files(in: "").isEmpty
        if model.isLoading && model.notes.isEmpty && !hasRootFiles { return .loading }
        if let message = model.scanErrorMessage, model.notes.isEmpty, !hasRootFiles {
            return .error(message)
        }
        // A vault holding only root attachments is not empty: the attachment
        // rows below the grid are its content.
        if model.hasLoadedOnce,
           model.notes.isEmpty,
           model.domainNodes.isEmpty,
           !hasRootFiles {
            return .empty
        }
        return nil
    }

    @ViewBuilder private func placeholderView(_ placeholder: Placeholder) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            switch placeholder {
            case .loading:
                loadingState
            case .error(let message):
                errorState(message)
            case .empty:
                emptyState
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var body: some View {
        Group {
            if let placeholder {
                placeholderView(placeholder)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if searching {
                            searchSheet
                        } else {
                            indexContent
                        }
                    }
                    .padding(.horizontal, WikiStyle.inset)
                    .padding(.top, 8)
                    .padding(.bottom, 100)
                }
                .refreshable { await model.refresh() }
            }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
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
        .wikiDeleteConfirmation(model: model, target: $deleteTarget)
        .sheet(item: $nameAction) { action in
            WikiNameSheet(model: model, action: action) { _ in }
        }
        .sheet(item: $moveTarget) { target in
            WikiFolderPickerSheet(
                model: model,
                sourcePath: target.path,
                isDirectory: target.isDirectory
            ) { destination in
                Task {
                    let moved = await model.moveItem(path: target.path, to: destination)
                    if moved == nil {
                        moveError = model.errorMessage
                            ?? String(localized: "操作没有完成，请重试。")
                    }
                }
            }
        }
        .sheet(item: $previewTarget) { target in
            WikiFilePreviewSheet(model: model, path: target.path, name: target.name)
        }
        .sheet(item: $sharedFile) { file in
            WorkspaceFileActivitySheet(file: file) { error in
                sharedFile = nil
                if let error { shareError = error }
            }
        }
        .alert(
            String(localized: "没能分享"),
            isPresented: Binding(
                get: { shareError != nil },
                set: { presented in
                    if !presented { shareError = nil }
                }
            )
        ) {
            Button(String(localized: "好"), role: .cancel) { shareError = nil }
        } message: {
            Text(shareError ?? "")
        }
        .alert(
            String(localized: "移动失败"),
            isPresented: Binding(
                get: { moveError != nil },
                set: { presented in
                    if !presented {
                        moveError = nil
                        model.errorMessage = nil
                    }
                }
            )
        ) {
            Button(String(localized: "好"), role: .cancel) { moveError = nil }
        } message: {
            Text(moveError ?? "")
        }
    }

    private func presentNameAction(_ action: WikiNameAction) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            nameAction = action
        }
    }

    private func share(_ attachment: WikiAttachmentSummary) {
        Task {
            do {
                sharedFile = try await model.download(path: attachment.path)
            } catch {
                shareError = WikiFileErrorMapping.message(for: error)
            }
        }
    }

    // MARK: - Index

    private var previewKey: String {
        model.looseNotes
            .map { "\($0.path)#\($0.modified.timeIntervalSince1970)" }
            .joined(separator: "|")
    }

    private var indexContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                rootHeader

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
                            attachmentCount: model.subtreeAttachmentCount(in: node.path),
                            scheme: scheme,
                            action: { path.append(.domain(node.path)) },
                            onCompose: onCompose,
                            onRename: {
                                presentNameAction(
                                    .rename(path: node.path, currentName: node.name)
                                )
                            },
                            onDelete: {
                                deleteTarget = WikiDeleteTarget(
                                    path: node.path,
                                    name: node.name,
                                    isDirectory: true
                                )
                            }
                        )
                    }

                    // Root-level notes are the same layer as the top-level
                    // folders, so they continue the same grid and row rhythm
                    // instead of starting a second section.
                    ForEach(model.looseNotes) { note in
                        WikiLooseNoteCard(
                            note: note,
                            preview: model.preview(for: note.path),
                            scheme: scheme,
                            action: {
                                path.append(.note(note.path))
                            },
                            onDelete: {
                                deleteTarget = WikiDeleteTarget(
                                    path: note.path,
                                    name: note.title,
                                    isDirectory: false
                                )
                            }
                        )
                    }
                }

                rootAttachments

                if model.attachmentsTruncated {
                    WikiAttachmentTruncationNotice()
                }
            }

            WikiCountsFooter(model: model)
        }
        // Match the column gap to the outer gutters: the old 28/12 pair read
        // as a narrow middle between wide sides.
        .padding(.horizontal, 8)
    }

    /// Root-level attachments, below the card grid. Folder attachments live on
    /// their domain page; this keeps a file uploaded to the vault root visible.
    @ViewBuilder private var rootAttachments: some View {
        let items = model.files(in: "")
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("附件")
                        .font(WikiStyle.font(13, weight: .medium))
                        .foregroundStyle(WikiStyle.header(scheme))
                    Text(String(format: String(localized: "%lld 个文件"), items.count))
                        .font(WikiStyle.mono(10))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { attachment in
                        Button {
                            previewTarget = WikiPreviewTarget(
                                path: attachment.path,
                                name: attachment.name
                            )
                        } label: {
                            WikiAttachmentRowContent(attachment: attachment)
                        }
                        .buttonStyle(WikiPressStyle())
                        .contextMenu { attachmentMenu(attachment) }
                        if attachment.id != items.last?.id {
                            Rectangle()
                                .fill(WikiStyle.hairline(scheme))
                                .frame(height: 0.5)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
            }
        }
    }

    @ViewBuilder private func attachmentMenu(_ attachment: WikiAttachmentSummary) -> some View {
        Button {
            previewTarget = WikiPreviewTarget(path: attachment.path, name: attachment.name)
        } label: {
            Label("预览", systemImage: "eye")
        }
        Button {
            share(attachment)
        } label: {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        Button {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(280))
                moveTarget = WikiMoveTarget(
                    path: attachment.path,
                    name: attachment.name,
                    isDirectory: false
                )
            }
        } label: {
            Label("移动到…", systemImage: "folder")
        }
        Button {
            presentNameAction(.rename(path: attachment.path, currentName: attachment.name))
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button(role: .destructive) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(280))
                deleteTarget = WikiDeleteTarget(
                    path: attachment.path,
                    name: attachment.name,
                    isDirectory: false
                )
            }
        } label: {
            Label("删除", menuSymbol: "anthropicon.trash", destructive: true)
        }
    }

    /// The page is the vault's root layer: its own folders and root files,
    /// nothing deeper. The counts therefore describe this layer, not the
    /// whole vault (the footer keeps the vault totals).
    private var rootHeader: some View {
        HStack(spacing: 6) {
            Text("根层")
                .font(WikiStyle.font(13, weight: .medium))
                .foregroundStyle(WikiStyle.header(scheme))
            Spacer(minLength: 8)
            Text("\(model.domainNodes.count) 个文件夹 · \(model.looseNotes.count) 篇笔记")
                .font(WikiStyle.font(10.5, weight: .medium))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
        }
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
                    .font(WikiStyle.font(10.5, weight: .medium))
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
                        .contextMenu {
                            Button(role: .destructive) {
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(280))
                                    deleteTarget = WikiDeleteTarget(
                                        path: note.path,
                                        name: note.title,
                                        isDirectory: false
                                    )
                                }
                            } label: {
                                Label("删除", menuSymbol: "anthropicon.trash", destructive: true)
                            }
                        }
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
    }
}

// MARK: - Domain card

/// One top-level folder as a rounded square on the desk's paper surface. The
/// outer silhouette stays square; the folder identity is the official folder
/// glyph, the warm paper tone and the count, not an external tab.
struct WikiDomainCard: View {
    let node: WikiTreeNode
    /// Non-markdown files under this folder. A folder with files but no notes
    /// says "N 个文件" instead of claiming to be empty.
    var attachmentCount: Int = 0
    let scheme: ColorScheme
    let action: () -> Void
    /// Long-press "new note in this folder". The home delays before presenting
    /// the composer, like the folder rows' context menus.
    let onCompose: (String) -> Void
    /// Long-press rename/delete for the top-level folder itself.
    var onRename: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    private var previews: [String] {
        if !node.notes.isEmpty {
            return node.notes.prefix(2).map(\.title)
        }
        return node.children.prefix(2).map(\.name)
    }

    private var meta: String {
        if node.noteCount == 0 {
            return attachmentCount > 0 ? "\(attachmentCount) 个文件" : "空"
        }
        var parts: [String] = []
        if node.folderCount > 0 {
            parts.append("\(node.folderCount) 个文件夹")
        }
        parts.append(node.latestModified.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    private var accessibilityTitle: String {
        if node.noteCount > 0 {
            return "\(node.name)，\(node.noteCount) 篇"
        }
        if attachmentCount > 0 {
            return "\(node.name)，\(attachmentCount) 个文件"
        }
        return "\(node.name)，空"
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
                Label("在「\(node.name)」里新建笔记", systemImage: "square.and.pencil")
            }
            if let onRename {
                Button(action: onRename) {
                    Label("重命名", systemImage: "pencil")
                }
            }
            if let onDelete {
                Button(role: .destructive) {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(280))
                        onDelete()
                    }
                } label: {
                    Label("删除", menuSymbol: "anthropicon.trash", destructive: true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityTitle))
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
    /// Long-press delete. The card defers like the folder cards so the menu
    /// finishes dismissing before the confirmation appears.
    let onDelete: () -> Void

    var body: some View {
        Button(action: action) {
            GeometryReader { proxy in
                ZStack(alignment: .bottomLeading) {
                    previewContent
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .padding(.bottom, 64)
                        .frame(
                            width: proxy.size.width,
                            height: proxy.size.height,
                            alignment: .topLeading
                        )
                        .clipped()

                    bottomFade
                        .frame(width: proxy.size.width, height: 84)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)

                    VStack(alignment: .leading, spacing: 0) {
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
                    .frame(width: proxy.size.width, alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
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
            .overlay {
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(
                        WikiStyle.cardBorder(scheme),
                        lineWidth: 1 / UIScreen.main.scale
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(WikiFolderPressStyle())
        .contextMenu {
            Button(role: .destructive) {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    onDelete()
                }
            } label: {
                Label("删除", menuSymbol: "anthropicon.trash", destructive: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text("\(note.title)，\(note.modified.formatted(.relative(presentation: .named)))")
        )
        .accessibilityAddTraits(.isButton)
    }

    /// The note's opening markdown is the card itself, cropped to the card's
    /// rounded square; the title/time sit on a white fade at the bottom.
    @ViewBuilder private var previewContent: some View {
        if let preview, !preview.isEmpty {
            StructuredText(markdown: WikiLinkParser.rewriteMarkdown(preview))
                .font(.system(size: 6))
                .foregroundStyle(WikiStyle.ink(scheme).opacity(0.68))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(0..<8, id: \.self) { index in
                    Capsule()
                        .fill(WikiStyle.ink(scheme).opacity(0.10))
                        .frame(
                            width: index == 0 ? 52 : CGFloat(70 + (index % 3) * 10),
                            height: 2.5
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var bottomFade: some View {
        LinearGradient(
            colors: [
                WikiStyle.card(scheme).opacity(0),
                WikiStyle.card(scheme).opacity(0.94),
                WikiStyle.card(scheme)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - Counts footer

/// Vault totals and the last completed sync, centred below the cards. Live
/// scanning state stays in the title cloud; this line only reports the fact.
struct WikiCountsFooter: View {
    let model: WikiModel

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 6) {
                Text("\(model.notes.count) 篇 · \(model.attachments.count) 个文件 · \(model.folderTotal) 个文件夹")
                    .foregroundStyle(WikiStyle.secondary(scheme))

                if model.isShowingCachedData {
                    Button(String(localized: "离线 · 显示本地缓存")) {
                        Task { await model.refresh() }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WikiStyle.amber(scheme))
                } else if model.scanErrorMessage != nil {
                    Button("同步没完成") {
                        Task { await model.refresh() }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WikiStyle.amber(scheme))
                }
            }

            if let lastScanAt = model.lastScanAt {
                Text("上次同步 \(lastScanAt.formatted(.relative(presentation: .named)))")
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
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
