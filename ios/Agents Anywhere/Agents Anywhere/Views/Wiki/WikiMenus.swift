import SwiftUI

/// The top-right "⋯" menu shared by the vault home and a domain page: sort,
/// refresh, a folder-scoped new note, and (inside a domain) expand/collapse all.
struct WikiMoreMenu: View {
    let model: WikiModel
    var folder: String = ""
    var showsTreeActions = false
    /// Home only: open the drag-reorder sheet.
    var onReorder: (() -> Void)? = nil
    /// Home only: push the relationship graph.
    var onGraph: (() -> Void)? = nil
    /// Opens the new-folder sheet scoped to `folder`.
    var onNewFolder: (() -> Void)? = nil
    /// Opens the upload sheet scoped to `folder`.
    var onUpload: (() -> Void)? = nil
    /// Home only: push the recently-deleted screen.
    var onTrash: (() -> Void)? = nil
    let onCreate: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Menu {
            Picker(
                "排序方式",
                selection: Binding(
                    get: { model.sortOrder },
                    set: { model.setSortOrder($0) }
                )
            ) {
                ForEach(WikiSortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }

            Divider()

            Button {
                Task { await model.refresh() }
            } label: {
                Label("刷新", menuSymbol: "anthropicon.arrowClockwise")
            }

            Button(action: onCreate) {
                Label("新建笔记", systemImage: "square.and.pencil")
            }

            if let onNewFolder {
                Button(action: onNewFolder) {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }
            }

            if let onUpload {
                Button(action: onUpload) {
                    Label("上传文件", systemImage: "square.and.arrow.up")
                }
            }

            if let onGraph {
                Divider()
                Button(action: onGraph) {
                    Label("关系图谱", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }

            if let onReorder {
                Button(action: onReorder) {
                    Label("拖动排序", systemImage: "arrow.up.arrow.down")
                }
            }

            if let onTrash {
                Divider()
                Button(action: onTrash) {
                    Label("最近删除", systemImage: "trash")
                }
            }

            if showsTreeActions {
                Divider()
                Button {
                    model.expandAll(in: folder)
                } label: {
                    Label("展开全部", menuSymbol: "anthropicon.caretRight")
                }
                Button {
                    model.collapseAll(in: folder)
                } label: {
                    Label("收起全部", menuSymbol: "anthropicon.caretDown")
                }
            }
        } label: {
            AppSymbol("anthropicon.dotsHorizontal", size: 18)
                .foregroundStyle(WikiStyle.ink(scheme))
                .frame(width: 28, height: 28)
        }
        .accessibilityLabel("更多")
    }
}
