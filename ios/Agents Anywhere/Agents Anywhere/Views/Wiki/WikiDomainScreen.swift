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
            }
        }

        append(model.tree(in: folder), level: 0)
        for note in model.directNotes(in: folder) {
            result.append(WikiVisibleRow(id: "n:" + note.path, level: 0, kind: .note(note)))
        }
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header

                if rows.isEmpty {
                    emptyState
                } else {
                    treeSheet
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 10)
            .padding(.bottom, 30)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                WikiMoreMenu(model: model, folder: folder, showsTreeActions: true) {
                    onCompose(folder)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: model.expandedFolders)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("\(model.subtreeNoteCount(in: folder)) 篇")
                .font(WikiStyle.mono(10.5))
            Circle()
                .fill(WikiStyle.secondary(scheme).opacity(0.4))
                .frame(width: 3, height: 3)
            Text("\(model.subtreeFolderCount(in: folder)) 个文件夹")
                .font(WikiStyle.mono(10.5))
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
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
    }

    private func folderRow(_ node: WikiTreeNode, level: Int) -> some View {
        let expanded = model.expandedFolders.contains(node.path)
        return Button {
            withAnimation(.snappy(duration: 0.22)) {
                model.toggleFolder(node.path)
            }
        } label: {
            HStack(spacing: 8) {
                WikiTreeIndent(level: level, scheme: scheme)
                AppSymbol("anthropicon.caretRight", size: 10)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                    .frame(width: 12)
                    .accessibilityHidden(true)
                AppSymbol("anthropicon.folder", size: 14)
                    .foregroundStyle(WikiStyle.text300(scheme).opacity(0.85))
                Text(node.name)
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("\(node.noteCount)")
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
                Label("在「\(node.name)」里新建笔记", menuSymbol: "anthropicon.fileAdd")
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
        }
    }

    private func noteRow(_ note: WikiNoteSummary, level: Int) -> some View {
        Button {
            path.append(.note(note.path))
        } label: {
            HStack(spacing: 8) {
                WikiTreeIndent(level: level, scheme: scheme)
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
        .padding(.top, 64)
        .padding(.horizontal, 24)
    }
}

// MARK: - Rows

private struct WikiVisibleRow: Identifiable {
    enum Kind {
        case folder(WikiTreeNode)
        case note(WikiNoteSummary)
    }

    let id: String
    let level: Int
    let kind: Kind
}

/// The 14 pt indent columns, with a hairline at the start of every ancestor
/// level. The line stops with its row, like a file tree.
private struct WikiTreeIndent: View {
    let level: Int
    let scheme: ColorScheme

    private var count: Int { max(level, 0) }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(0..<count), id: \.self) { _ in
                Rectangle()
                    .fill(WikiStyle.hairline(scheme).opacity(0.9))
                    .frame(width: 0.5)
                    .frame(width: 14, alignment: .leading)
            }
        }
        .padding(.leading, count > 0 ? 5 : 0)
        .frame(width: CGFloat(count) * 14 + (count > 0 ? 5 : 0), alignment: .leading)
        .accessibilityHidden(true)
    }
}
