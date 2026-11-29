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

// MARK: - Delete confirmation

/// The confirmation shared by note rows on the vault home and domain pages.
/// Deleting goes through `WikiModel.delete` (the connector's move-to-trash
/// path; folders have no delete), then rescans so counts and the root grid
/// repaint even if the file had already vanished on the connector. A failed
/// delete leaves the row in place and reports through the model's
/// `errorMessage`, like the other vault actions.
struct WikiDeleteNoteConfirmation: ViewModifier {
    let model: WikiModel
    @Binding var note: WikiNoteSummary?
    @State private var errorText: String?

    private var isPresented: Binding<Bool> {
        Binding(
            get: { note != nil },
            set: { presented in
                if !presented { note = nil }
            }
        )
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            note.map { String(localized: "删除「\($0.title)」？") } ?? String(localized: "删除这篇笔记？"),
            isPresented: isPresented,
            titleVisibility: .visible,
            presenting: note
        ) { target in
            Button("删除", role: .destructive) {
                Task {
                    model.errorMessage = nil
                    await model.delete(path: target.path)
                    if let message = model.errorMessage {
                        errorText = message
                    } else {
                        // Rescan so a file that vanished on the connector also
                        // leaves the row; `delete` already drops it locally.
                        await model.refresh()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("笔记会移到库内的 .trash 文件夹，之后可以手动恢复。")
        }
        .alert("删除失败", isPresented: Binding(
            get: { errorText != nil },
            set: { presented in
                if !presented {
                    errorText = nil
                    model.errorMessage = nil
                }
            }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
    }
}

extension View {
    func wikiDeleteNoteConfirmation(
        model: WikiModel,
        note: Binding<WikiNoteSummary?>
    ) -> some View {
        modifier(WikiDeleteNoteConfirmation(model: model, note: note))
    }
}
