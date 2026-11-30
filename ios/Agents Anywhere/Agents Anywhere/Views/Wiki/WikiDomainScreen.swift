import SwiftUI

/// One domain: a collapsible tree on a single sheet. Folders show the official
/// caret (the same `anthropicon.caretRight` the device and sidebar rows use,
/// rotated 90° when open); indentation is 14 pt per level with a hairline guide.
/// Everything is collapsed on first visit.
struct WikiDomainScreen: View {
    let model: WikiModel
    let folder: String
    @Binding var path: [WikiRoute]
    var onCompose: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var deleteTarget: WikiDeleteTarget?
    @State private var nameAction: WikiNameAction?
    @State private var moveTarget: WikiMoveTarget?
    @State private var uploadTarget: WikiUploadTarget?
    @State private var previewTarget: WikiPreviewTarget?
    @State private var sharedFile: WorkspaceDownloadedFile?
    @State private var shareError: String?
    @State private var moveError: String?

    private var title: String {
        folder.split(separator: "/").last.map(String.init) ?? folder
    }

    private var rows: [WikiVisibleRow] {
        var result: [WikiVisibleRow] = []

        func append(_ nodes: [WikiTreeNode], level: Int) {
            for node in nodes {
                result.append(WikiVisibleRow(id: "f:" + node.path, level: level, kind: .folder(node)))
                guard model.expandedFolders.contains(node.path) else { continue }
                append(node.children, level: level + 1)
                for note in node.notes {
                    result.append(
                        WikiVisibleRow(id: "n:" + note.path, level: level + 1, kind: .note(note))
                    )
                }
                for attachment in model.files(in: node.path) {
                    result.append(
                        WikiVisibleRow(
                            id: "a:" + attachment.path,
                            level: level + 1,
                            kind: .attachment(attachment)
                        )
                    )
                }
            }
        }

        append(model.tree(in: folder), level: 0)
        for note in model.directNotes(in: folder) {
            result.append(WikiVisibleRow(id: "n:" + note.path, level: 0, kind: .note(note)))
        }
        for attachment in model.files(in: folder) {
            result.append(
                WikiVisibleRow(id: "a:" + attachment.path, level: 0, kind: .attachment(attachment))
            )
        }
        return result
    }

    var body: some View {
        Group {
            if rows.isEmpty {
                // Empty folders have nothing to scroll: centre the placeholder
                // in the space under the header instead of pinning it high.
                VStack(spacing: 12) {
                    header
                    Spacer(minLength: 0)
                    emptyState
                    if model.attachmentsTruncated {
                        WikiAttachmentTruncationNotice()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, WikiStyle.inset)
                .padding(.top, 10)
                .padding(.bottom, 30)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        header
                        treeSheet
                        if model.attachmentsTruncated {
                            WikiAttachmentTruncationNotice()
                        }
                    }
                    .padding(.horizontal, WikiStyle.inset)
                    .padding(.top, 10)
                    .padding(.bottom, 30)
                }
            }
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                WikiMoreMenu(
                    model: model,
                    folder: folder,
                    showsTreeActions: true,
                    onNewFolder: { presentNameAction(.newFolder(parent: folder)) },
                    onUpload: { presentUpload(folder) }
                ) {
                    onCompose(folder)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: model.expandedFolders)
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
        .sheet(item: $uploadTarget) { target in
            WikiUploadSheet(model: model, folder: target.folder)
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
        .wikiDeleteConfirmation(model: model, target: $deleteTarget)
    }

    private func presentNameAction(_ action: WikiNameAction) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            nameAction = action
        }
    }

    private func presentUpload(_ targetFolder: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            uploadTarget = WikiUploadTarget(folder: targetFolder)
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

    private var header: some View {
        let fileCount = model.subtreeAttachmentCount(in: folder)
        return HStack(spacing: 6) {
            Text("\(model.subtreeNoteCount(in: folder)) 篇")
            Circle()
                .fill(WikiStyle.secondary(scheme).opacity(0.4))
                .frame(width: 3, height: 3)
            if fileCount > 0 {
                Text("\(fileCount) 个文件")
                Circle()
                    .fill(WikiStyle.secondary(scheme).opacity(0.4))
                    .frame(width: 3, height: 3)
            }
            Text("\(model.subtreeFolderCount(in: folder)) 个文件夹")
            Spacer(minLength: 8)
        }
        .font(WikiStyle.font(10.5, weight: .medium))
        .foregroundStyle(WikiStyle.secondary(scheme))
    }

    private var treeSheet: some View {
        // Lazy on purpose: the wiki tab stays mounted offscreen, and the shell
        // re-evaluates bodies on tab switches. "Expand all" must not build
        // hundreds of rows offscreen (2026-11-26 tab-lag lesson).
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                switch row.kind {
                case .folder(let node):
                    folderRow(node, level: row.level)
                case .note(let note):
                    noteRow(note, level: row.level)
                case .attachment(let attachment):
                    attachmentRow(attachment, level: row.level)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
    }

    /// Note count normally; a folder holding files but no notes reports its
    /// file count instead, so it never reads as empty.
    private func folderCountLabel(_ node: WikiTreeNode) -> String {
        if node.noteCount == 0 {
            let fileCount = model.subtreeAttachmentCount(in: node.path)
            if fileCount > 0 { return "\(fileCount) 个文件" }
        }
        return "\(node.noteCount)"
    }

    private func folderRow(_ node: WikiTreeNode, level: Int) -> some View {
        let expanded = model.expandedFolders.contains(node.path)
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                model.toggleFolder(node.path)
            }
        } label: {
            HStack(spacing: 8) {
                WikiTreeIndent(level: level)
                AppSymbol("anthropicon.caretRight", size: 10)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                    .frame(width: 12)
                    .accessibilityHidden(true)
                Text(node.name)
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(folderCountLabel(node))
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
            }
            .frame(minHeight: 42)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onCompose(node.path)
            } label: {
                Label("在「\(node.name)」里新建笔记", systemImage: "square.and.pencil")
            }
            Button {
                presentNameAction(.newFolder(parent: node.path))
            } label: {
                Label("新建子文件夹", systemImage: "folder.badge.plus")
            }
            Button {
                presentUpload(node.path)
            } label: {
                Label("上传到这里", systemImage: "square.and.arrow.up")
            }
            Button {
                withAnimation(.snappy) {
                    if expanded {
                        model.collapseAll(in: node.path)
                    } else {
                        model.expandAll(in: node.path, includeSelf: true)
                    }
                }
            } label: {
                Label(
                    expanded ? "收起全部" : "展开全部",
                    menuSymbol: expanded ? "anthropicon.caretDown" : "anthropicon.caretRight"
                )
            }
            Divider()
            Button {
                presentNameAction(.rename(path: node.path, currentName: node.name))
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    moveTarget = WikiMoveTarget(
                        path: node.path,
                        name: node.name,
                        isDirectory: true
                    )
                }
            } label: {
                Label("移动到…", systemImage: "folder")
            }
            Button(role: .destructive) {
                // Let the menu finish dismissing; the confirmation is otherwise
                // swallowed (same beat as the other menus).
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    deleteTarget = WikiDeleteTarget(
                        path: node.path,
                        name: node.name,
                        isDirectory: true
                    )
                }
            } label: {
                Label("删除", menuSymbol: "anthropicon.trash", destructive: true)
            }
        }
    }

    private func attachmentRow(_ attachment: WikiAttachmentSummary, level: Int) -> some View {
        Button {
            previewTarget = WikiPreviewTarget(path: attachment.path, name: attachment.name)
        } label: {
            WikiAttachmentRowContent(attachment: attachment, level: level)
        }
        .buttonStyle(WikiPressStyle())
        .contextMenu {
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
                presentNameAction(
                    .rename(path: attachment.path, currentName: attachment.name)
                )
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
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            Text(
                "\(attachment.name)，\(WikiFileFormat.size(attachment.size))，\(WikiFileFormat.relativeDate(attachment.modified))"
            )
        )
        .accessibilityAddTraits(.isButton)
    }

    private func noteRow(_ note: WikiNoteSummary, level: Int) -> some View {
        Button {
            path.append(.note(note.path))
        } label: {
            HStack(spacing: 8) {
                WikiTreeIndent(level: level)
                Text(note.title)
                    .font(WikiStyle.font(16))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(note.modified.formatted(.relative(presentation: .named)))
                    .font(WikiStyle.font(11.5))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                AppSymbol("anthropicon.caretRight", size: 11)
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.45))
            }
            .frame(minHeight: 46)
            .contentShape(.rect)
        }
        .buttonStyle(WikiPressStyle())
        .contextMenu {
            Button(role: .destructive) {
                // Let the menu finish dismissing; the confirmation is otherwise
                // swallowed (same beat as the home screen's entries).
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
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 0.5)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("这个文件夹里还没有笔记")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("新建一篇，或让 Agent 写在这里。")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button("新建笔记") {
                onCompose(folder)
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
}

// MARK: - Rows

private struct WikiVisibleRow: Identifiable {
    enum Kind {
        case folder(WikiTreeNode)
        case note(WikiNoteSummary)
        case attachment(WikiAttachmentSummary)
    }

    let id: String
    let level: Int
    let kind: Kind
}

/// Indentation only. The old per-row hairline stacked into one long line at
/// the card's left margin, which read as a stray border once the folder glyph
/// was removed; the caret now carries the hierarchy.
private struct WikiTreeIndent: View {
    let level: Int

    private var count: Int { max(level, 0) }

    var body: some View {
        Color.clear
            .frame(
                width: CGFloat(count) * 22 + (count > 0 ? 8 : 0),
                height: 0
            )
            .accessibilityHidden(true)
    }
}
