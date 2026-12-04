import SwiftUI

/// Recently deleted items, grouped by the connector's trash batch (newest
/// first) with the legacy `时间戳-名字` entries in their own group. Supports
/// preview, multi-select, restore (with a keep-both fallback), permanent
/// deletion and emptying the whole trash.
struct WikiTrashScreen: View {
    let model: WikiModel

    @Environment(\.colorScheme) private var scheme
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var previewEntry: WikiTrashEntry?
    @State private var dialog: TrashDialog?
    @State private var failures: [WikiTrashFailure] = []
    @State private var busy = false

    /// One confirmation dialog serves purge, empty and the restore conflict;
    /// stacking several `.confirmationDialog` modifiers on the same view is
    /// unreliable, so the payload decides which buttons appear.
    private enum TrashDialog: Identifiable {
        case purge([WikiTrashEntry])
        case empty
        case conflict([WikiTrashEntry])

        var id: String {
            switch self {
            case .purge: return "purge"
            case .empty: return "empty"
            case .conflict: return "conflict"
            }
        }

        var title: String {
            switch self {
            case let .purge(entries):
                return String(format: String(localized: "永久删除这 %lld 项？"), entries.count)
            case .empty:
                return String(localized: "清空回收站？")
            case .conflict:
                return String(localized: "原位置已有同名项目")
            }
        }

        var message: String {
            switch self {
            case .purge:
                return String(localized: "永久删除后无法恢复。")
            case .empty:
                return String(localized: "回收站里的项目会被永久删除，无法恢复。")
            case .conflict:
                return String(localized: "选择「保留两者」会把恢复的项目改名，例如「名字 2」。")
            }
        }
    }

    private var selectedEntries: [WikiTrashEntry] {
        (model.trashSnapshot?.entries ?? []).filter { selected.contains($0.id) }
    }

    var body: some View {
        Group {
            if let message = model.trashErrorMessage,
               model.trashGroups.isEmpty,
               !model.isTrashLoading {
                errorState(message)
            } else if model.trashSnapshot == nil
                || (model.isTrashLoading && model.trashGroups.isEmpty) {
                loadingState
            } else if model.trashGroups.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .navigationTitle(String(localized: "最近删除"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting {
                selectionBar
            }
        }
        .task { await model.loadTrash() }
        .sheet(item: $previewEntry) { entry in
            WikiFilePreviewSheet(model: model, path: entry.trashedPath, name: entry.name)
        }
        .confirmationDialog(
            dialog?.title ?? "",
            isPresented: Binding(
                get: { dialog != nil },
                set: { presented in
                    if !presented { dialog = nil }
                }
            ),
            titleVisibility: .visible,
            presenting: dialog
        ) { current in
            switch current {
            case let .purge(entries):
                Button(String(localized: "永久删除"), role: .destructive) {
                    dialog = nil
                    runPurge(entries)
                }
                Button(String(localized: "取消"), role: .cancel) { dialog = nil }
            case .empty:
                Button(String(localized: "清空回收站"), role: .destructive) {
                    dialog = nil
                    Task { await emptyTrash() }
                }
                Button(String(localized: "取消"), role: .cancel) { dialog = nil }
            case let .conflict(entries):
                Button(String(localized: "保留两者")) {
                    dialog = nil
                    runRestore(entries, keepBoth: true)
                }
                Button(String(localized: "取消"), role: .cancel) { dialog = nil }
            }
        } message: { current in
            Text(current.message)
        }
        .popupHaptic(dialog != nil)
        .alert(
            failuresTitle,
            isPresented: Binding(
                get: { !failures.isEmpty },
                set: { presented in
                    if !presented { failures = [] }
                }
            )
        ) {
            Button(String(localized: "好"), role: .cancel) { failures = [] }
        } message: {
            Text(failureMessage)
        }
    }

    // MARK: - List

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(model.trashGroups) { group in
                    groupSection(group)
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 10)
            .padding(.bottom, selecting ? 90 : 30)
        }
        .refreshable { await model.loadTrash() }
    }

    private func groupSection(_ group: WikiTrashGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(groupTitle(group))
                    .font(WikiStyle.font(12, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Text(String(format: String(localized: "%lld 项"), group.entries.count))
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(group.entries) { entry in
                    entryRow(entry)
                    if entry.id != group.entries.last?.id {
                        Rectangle()
                            .fill(WikiStyle.hairline(scheme))
                            .frame(height: 0.5)
                    }
                }
            }
            .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
        }
    }

    private func groupTitle(_ group: WikiTrashGroup) -> String {
        if group.isLegacy { return String(localized: "旧格式") }
        if let date = group.deletedAt {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        return group.batch ?? String(localized: "更早删除")
    }

    private func entryRow(_ entry: WikiTrashEntry) -> some View {
        Button {
            handleTap(entry)
        } label: {
            HStack(spacing: 10) {
                if selecting {
                    Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(selected.contains(entry.id) ? WikiStyle.accent : WikiStyle.secondary(scheme).opacity(0.6))
                        .accessibilityHidden(true)
                }
                Image(systemName: entry.isDirectory ? "folder" : WikiFileKind(name: entry.name).symbolName)
                    .font(.system(size: 15))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(WikiStyle.font(15))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(1)
                    if let original = entry.originalPath, !original.isEmpty {
                        Text(original)
                            .font(WikiStyle.mono(9.5))
                            .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if entry.isLegacy {
                        Text("旧格式，恢复到库根目录")
                            .font(WikiStyle.font(10))
                            .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    if let size = entry.size, !entry.isDirectory {
                        Text(WikiFileFormat.size(size))
                            .font(WikiStyle.mono(9.5))
                            .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                    }
                    if let deletedAt = entry.deletedAt {
                        Text(WikiFileFormat.relativeDate(deletedAt))
                            .font(WikiStyle.font(9.5))
                            .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
                    }
                }
            }
            .frame(minHeight: 48)
            .contentShape(.rect)
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    requestRestore([entry])
                }
            } label: {
                Label(String(localized: "恢复"), systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    requestPurge([entry])
                }
            } label: {
                Label(String(localized: "永久删除"), systemImage: "trash.slash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            Text(
                entry.originalPath.map { "\(entry.name)，\($0)" } ?? entry.name
            )
        )
    }

    // MARK: - Toolbar / selection bar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if !(model.trashGroups.isEmpty) {
                Button(selecting ? String(localized: "完成") : String(localized: "选择")) {
                    selecting.toggle()
                    if !selecting { selected.removeAll() }
                }
                .disabled(busy)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button(role: .destructive) {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        dialog = .empty
                    }
                } label: {
                    Label(String(localized: "清空回收站"), systemImage: "trash")
                }
                .disabled(busy || model.trashGroups.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel(String(localized: "更多"))
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Text(String(format: String(localized: "已选择 %lld 项"), selected.count))
                .font(WikiStyle.font(12))
                .foregroundStyle(WikiStyle.secondary(scheme))
            Spacer(minLength: 0)
            Button {
                requestRestore(selectedEntries)
            } label: {
                Label(String(localized: "恢复"), systemImage: "arrow.uturn.backward")
                    .font(WikiStyle.font(13, weight: .medium))
            }
            .disabled(selected.isEmpty || busy)

            Button(role: .destructive) {
                requestPurge(selectedEntries)
            } label: {
                Label(String(localized: "永久删除"), systemImage: "trash.slash")
                    .font(WikiStyle.font(13, weight: .medium))
            }
            .disabled(selected.isEmpty || busy)
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView().tint(WikiStyle.accent)
            Text("正在读取…")
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("没能读取回收站")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(message)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button(String(localized: "重试")) {
                Task { await model.loadTrash() }
            }
            .font(WikiStyle.font(13, weight: .medium))
            .foregroundStyle(WikiStyle.blue(scheme))
            .underline()
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .padding(.horizontal, 24)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("回收站是空的")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("删除的笔记和附件会先放在这里，可以随时恢复。")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 24)
    }

    private var failuresTitle: String {
        String(format: String(localized: "%lld 项没有完成"), failures.count)
    }

    private var failureMessage: String {
        failures.map { "\($0.entry.name)：\($0.message)" }.joined(separator: "\n")
    }

    // MARK: - Actions

    private func handleTap(_ entry: WikiTrashEntry) {
        if selecting {
            if selected.contains(entry.id) {
                selected.remove(entry.id)
            } else {
                selected.insert(entry.id)
            }
            return
        }
        if entry.isDirectory {
            selecting = true
            selected = [entry.id]
        } else {
            previewEntry = entry
        }
    }

    private func requestRestore(_ entries: [WikiTrashEntry]) {
        guard !entries.isEmpty, !busy else { return }
        if model.restoreConflicts(entries) {
            dialog = .conflict(entries)
        } else {
            runRestore(entries, keepBoth: false)
        }
    }

    private func runRestore(_ entries: [WikiTrashEntry], keepBoth: Bool) {
        guard !entries.isEmpty else { return }
        busy = true
        Task {
            let failures = await model.restore(entries, keepBoth: keepBoth)
            busy = false
            selected.removeAll()
            selecting = false
            self.failures = failures
        }
    }

    private func requestPurge(_ entries: [WikiTrashEntry]) {
        guard !entries.isEmpty else { return }
        dialog = .purge(entries)
    }

    private func runPurge(_ entries: [WikiTrashEntry]) {
        guard !entries.isEmpty else { return }
        busy = true
        Task {
            let failures = await model.purge(entries)
            busy = false
            selected.removeAll()
            selecting = false
            self.failures = failures
        }
    }

    private func emptyTrash() async {
        busy = true
        let failures = await model.emptyTrash()
        busy = false
        selected.removeAll()
        selecting = false
        self.failures = failures
    }
}
