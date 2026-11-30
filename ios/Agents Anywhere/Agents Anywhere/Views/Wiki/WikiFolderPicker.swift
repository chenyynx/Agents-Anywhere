import SwiftUI

/// Remote folder picker for the Wiki create flow.
///
/// Folders only (dotfiles hidden), breadcrumbs for deep trees, and a way out
/// of every load state: loading, empty, permission denied, offline, plain
/// failure (retry), and a typed path that does not exist yet (create it).
/// It reuses the same `fs/list` / `fs/mkdir` pair as the Devices file browser,
/// so there is no new backend contract.
struct WikiFolderPicker: View {
    @Environment(\.dismiss) private var dismiss

    let connectorId: V2ConnectorID
    let deviceName: String
    let deviceOS: String?
    /// The create flow's current path string. Blank opens the default vault
    /// path, matching the row's display and `addVault`'s fallback.
    let initialPath: String
    let isOnline: Bool
    let service: V2WorkspaceFilesService
    /// Receives the confirmed folder: `~/…` when it lives under the device
    /// home, otherwise the resolved absolute path.
    let onSelect: (String) -> Void

    @State private var model = WorkspaceFolderBrowserModel()
    @State private var requestedPath = "."
    @State private var reloadToken = 0
    @State private var newFolder: NewFolderRequest?
    /// Home resolution starts when the picker opens; confirming awaits it so
    /// a fast tap cannot silently produce an absolute path for a folder that
    /// would otherwise come back as `~/…`.
    @State private var homeTask: Task<Void, Never>?
    /// The confirm tap is waiting on home resolution. The button is disabled
    /// meanwhile, so a second tap cannot call back twice.
    @State private var confirming = false
    /// Set on disappearance: a swipe-down while the confirm wait is running
    /// must not write the path back (cancel changes nothing).
    @State private var isDismissed = false

    private var browseRoot: String { WorkspaceFolderPath.browseRoot(initialPath) }
    private var windowsFlavor: Bool {
        deviceOS == "windows"
            || ProjectWorkspacePath.windowsAnchor(model.resolvedPath) != nil
            || ProjectWorkspacePath.windowsAnchor(model.remoteHome ?? "") != nil
    }

    var body: some View {
        NavigationStack {
            List {
                if !isOnline { offlineRow }
                if let missing = model.missingTarget {
                    missingTargetRow(missing)
                } else if let type = model.targetType, type == "file" || type == "other" {
                    notAFolderRow
                }
                content
            }
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .toolbarBackground(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) { breadcrumbBar }
            .safeAreaInset(edge: .bottom) { confirmBar }
            .navigationTitle(String(localized: "选择文件夹"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newFolder = NewFolderRequest(mode: .named, directory: model.resolvedPath)
                    } label: {
                        Label(String(localized: "新建文件夹"), appSymbol: "folder.badge.plus")
                    }
                    .disabled(!model.canCreateFolder)
                    .accessibilityLabel(String(localized: "新建文件夹"))
                }
            }
            .refreshable { await loadCurrent() }
            .task(id: ReloadKey(connector: connectorId, root: browseRoot,
                                path: requestedPath, token: reloadToken)) {
                await loadCurrent()
            }
            .task {
                let task = Task {
                    await model.loadHome(connectorId: connectorId, service: service)
                }
                homeTask = task
                await task.value
            }
            .sheet(item: $newFolder) { request in
                NewFolderSheet(
                    mode: request.mode,
                    directory: request.directory,
                    windows: windowsFlavor,
                    connectorId: connectorId,
                    root: browseRoot,
                    service: service
                ) { created in
                    newFolder = nil
                    requestedPath = created
                    reloadToken += 1
                }
            }
        }
        .appSheetPresentation(.expanded)
        .onDisappear { isDismissed = true }
    }

    // MARK: - List content

    @ViewBuilder private var content: some View {
        if model.isLoading && model.directories.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "正在读取文件夹…"))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if let error = model.errorMessage, model.directories.isEmpty {
            failureView(error)
        } else {
            if let error = model.errorMessage {
                inlineFailureRow(error)
            }
            if model.isLoading {
                // Navigating from a non-empty listing keeps the old rows
                // visible; this row is the only sign that a load is running.
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "正在读取文件夹…"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if let parent = WorkspaceFolderPath.parent(model.resolvedPath) {
                Button {
                    open(parent)
                } label: {
                    HStack(spacing: 12) {
                        Label(String(localized: "上一级"), appSymbol: "arrow.up")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(model.isLoading)
            }
            if model.directories.isEmpty {
                ContentUnavailableView(
                    String(localized: "没有子文件夹"),
                    appSymbol: "folder",
                    description: Text(emptyFolderDescription)
                )
            } else {
                ForEach(model.directories) { entry in
                    folderRow(entry)
                }
            }
            if model.isTruncated {
                Label(String(localized: "文件夹太多，只显示了一部分。"), appSymbol: "ellipsis.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func folderRow(_ entry: V2WorkspaceEntry) -> some View {
        Button {
            open(entry.path)
        } label: {
            HStack(spacing: 12) {
                AppSymbol("folder")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(entry.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.isLoading)
        .accessibilityLabel(entry.name)
        .accessibilityHint(String(localized: "打开这个文件夹"))
    }

    private var offlineRow: some View {
        Label(String(localized: "设备不在线，文件夹可能读取失败。"), appSymbol: "wifi.slash")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func missingTargetRow(_ path: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(String(localized: "这个文件夹还不存在"), appSymbol: "folder")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(path)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button(String(localized: "创建文件夹")) {
                newFolder = NewFolderRequest(mode: .missing(path), directory: "")
            }
            .buttonStyle(.bordered)
            .accessibilityHint(String(localized: "在设备上创建这个文件夹，包括缺少的上级目录"))
        }
    }

    private var notAFolderRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(String(localized: "这个路径不是文件夹。"), appSymbol: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let target = model.targetPath {
                Text(target)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func failureView(_ error: String) -> some View {
        ContentUnavailableView {
            Label(errorTitle, appSymbol: "exclamationmark.triangle")
        } description: {
            Text(errorDescription(error))
        } actions: {
            Button(String(localized: "Retry")) { reload() }
                .buttonStyle(.borderedProminent)
            if requestedPath != WorkspaceFolderPath.homeRoot {
                Button(String(localized: "从主目录开始")) {
                    open(WorkspaceFolderPath.homeRoot)
                }
            }
        }
    }

    private func inlineFailureRow(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
            Text(errorDescription(error))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(String(localized: "Retry")) { reload() }
                .font(.footnote)
        }
    }

    /// "You can choose this folder" is only true for an existing directory; a
    /// missing/file target cannot be confirmed even though its nearest
    /// existing parent is listed.
    private var emptyFolderDescription: String {
        let type = model.targetType
        if type == "missing" || type == "file" || type == "other" {
            return String(localized: "这里没有可以进入的文件夹。")
        }
        return String(localized: "这里没有可以进入的文件夹。可以直接选这个文件夹，或新建一个。")
    }

    private var errorTitle: String {
        switch model.errorKind {
        case .permission: String(localized: "没有访问权限")
        case .offline: String(localized: "设备不在线")
        case .other: String(localized: "无法读取文件夹")
        }
    }

    private func errorDescription(_ error: String) -> String {
        switch model.errorKind {
        case .permission:
            String(localized: "设备不允许读取这个文件夹。换一个文件夹试试，或检查设备上的权限设置。")
        case .offline:
            String(localized: "连接不上这台设备。确认设备在线、运行着 Connector 后再重试。")
        case .other:
            error
        }
    }

    // MARK: - Breadcrumbs

    /// A horizontally scrolling trail; the deepest segment stays in view, and
    /// a single very long name is middle-truncated instead of pushing the
    /// ancestors off screen. The device name sits above it: with several
    /// paired machines it must be obvious whose disk is being browsed.
    private var breadcrumbBar: some View {
        let crumbs = WorkspaceFolderPath.breadcrumbs(for: model.resolvedPath)
        return VStack(alignment: .leading, spacing: 0) {
            if !deviceName.isEmpty {
                Text(deviceName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        if crumbs.isEmpty {
                            Text(displayedPath)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                                if index == crumbs.count - 1 {
                                    Text(crumb.title)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: 240, alignment: .leading)
                                        .id(crumb.id)
                                } else {
                                    Button {
                                        open(crumb.path)
                                    } label: {
                                        Text(crumb.title)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .frame(maxWidth: 240, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(model.isLoading)
                                    .accessibilityHint(String(localized: "跳转到这个文件夹"))
                                    .id(crumb.id)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .scrollIndicators(.hidden)
                .onAppear { scrollToLast(proxy, crumbs) }
                .onChange(of: model.resolvedPath) { _, _ in scrollToLast(proxy, crumbs) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "当前文件夹：\(displayedPath)"))
    }

    private func scrollToLast(_ proxy: ScrollViewProxy, _ crumbs: [WorkspaceFolderCrumb]) {
        guard let last = crumbs.last else { return }
        proxy.scrollTo(last.id, anchor: .trailing)
    }

    private var displayedPath: String {
        if !model.resolvedPath.isEmpty { return model.resolvedPath }
        if model.targetType == "directory" { return String(localized: "所有盘符") }
        return requestedPath == "." ? browseRoot : requestedPath
    }

    // MARK: - Confirm

    private var confirmBar: some View {
        VStack(spacing: 6) {
            if model.missingTarget != nil {
                Text(String(localized: "这个文件夹不存在，先创建或换一个文件夹。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            AppGlassButton(
                String(localized: "选此文件夹"),
                systemImage: "checkmark",
                style: .prominent,
                disabled: model.selectablePath == nil || confirming
            ) {
                confirmSelection()
            }
            .accessibilityHint(String(localized: "返回当前文件夹"))
        }
        .padding(16)
    }

    // MARK: - Actions

    private func confirmSelection() {
        guard !confirming else { return }
        // Snapshot at the tap. The wait below is only for home resolution, so
        // a navigation or reload that lands meanwhile must not change what
        // the user pointed at, and a dismissal must not write anything back.
        guard let path = model.selectablePath else { return }
        let windows = deviceOS == "windows"
            || ProjectWorkspacePath.windowsAnchor(model.remoteHome ?? "") != nil
            || ProjectWorkspacePath.windowsAnchor(path) != nil
        confirming = true
        Task { @MainActor in
            // Home resolution is a convenience for the `~` form; a failed
            // request still confirms with the absolute path.
            await homeTask?.value
            guard !isDismissed, !Task.isCancelled else { return }
            // A path under the device home goes back as `~/…`, the form the
            // create flow already stores, so vault-root dedupe hits.
            let selected = WorkspaceFolderPath.homeRelativePath(
                path,
                home: model.remoteHome,
                windows: windows
            ) ?? path
            onSelect(selected)
            dismiss()
        }
    }

    private func open(_ path: String) {
        guard path != requestedPath else {
            reload()
            return
        }
        requestedPath = path
    }

    private func reload() { reloadToken += 1 }

    private func loadCurrent() async {
        await model.load(
            connectorId: connectorId,
            root: browseRoot,
            path: requestedPath,
            service: service
        )
    }

    private struct ReloadKey: Equatable {
        let connector: String
        let root: String
        let path: String
        let token: Int
    }

    fileprivate struct NewFolderRequest: Identifiable {
        enum Mode: Equatable {
            case named
            case missing(String)
        }

        let id = UUID()
        let mode: Mode
        let directory: String
    }
}

// MARK: - New folder

/// Small create form for the picker. `named` appends a validated name under
/// the current folder; `missing` recreates the exact path the user typed
/// (the connector's `fs/mkdir` creates missing parents, so a default vault
/// like `~/AgentsAnywhere/wiki` needs one tap).
private struct NewFolderSheet: View {
    let mode: WikiFolderPicker.NewFolderRequest.Mode
    let directory: String
    let windows: Bool
    let connectorId: V2ConnectorID
    let root: String
    let service: V2WorkspaceFilesService
    let onCreate: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var working = false
    @State private var errorText: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                switch mode {
                case .named:
                    Section {
                        TextField(String(localized: "文件夹名称"), text: $name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($nameFocused)
                            .onSubmit { if canCreate { Task { await create() } } }
                    } footer: {
                        if let message = validationMessage {
                            Text(message).foregroundStyle(.red)
                        }
                        if !directory.isEmpty {
                            Text(String(localized: "会在「\(directory)」下创建。"))
                        }
                    }
                case .missing(let path):
                    Section {
                        Text(path)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    } footer: {
                        Text(String(localized: "缺少的上级文件夹会一起创建。"))
                    }
                }
                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(String(localized: "新建文件夹"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await create() }
                    } label: {
                        if working {
                            ProgressView()
                        } else {
                            Text(String(localized: "Create"))
                        }
                    }
                    .disabled(!canCreate || working)
                }
            }
            .interactiveDismissDisabled(working)
        }
        .appSheetPresentation(.compact)
        .onAppear {
            if case .named = mode { nameFocused = true }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var problem: WorkspaceFolderNameProblem? {
        WorkspaceFolderPath.folderNameProblem(name, windows: windows)
    }

    private var canCreate: Bool {
        switch mode {
        case .named: problem == nil
        case .missing: true
        }
    }

    private var validationMessage: String? {
        guard case .named = mode, !trimmedName.isEmpty, problem != nil else { return nil }
        switch problem {
        case .none: return nil
        case .empty?: return String(localized: "名称不能为空。")
        case .dotEntry?: return String(localized: "名称不能是「.」或「..」。")
        case .invalidCharacters?: return String(localized: "名称不能包含斜杠或特殊字符。")
        case .tooLong?: return String(localized: "名称太长。")
        case .windowsReserved?: return String(localized: "这个名称在 Windows 上不可用。")
        }
    }

    private func create() async {
        guard canCreate, !working else { return }
        let target: String
        switch mode {
        case .named:
            guard let joined = WorkspaceFolderPath.appending(trimmedName, to: directory) else { return }
            target = joined
        case .missing(let path):
            target = path
        }
        working = true
        errorText = nil
        do {
            let result = try await service.makeDirectory(
                connectorId: connectorId,
                root: root,
                path: target
            )
            try Task.checkCancellation()
            working = false
            onCreate(result.path ?? target)
            dismiss()
        } catch {
            working = false
            if !Task.isCancelled { errorText = error.localizedDescription }
        }
    }
}
