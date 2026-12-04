import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Presentation helpers

extension WikiFileKind {
    /// SF Symbol used by file rows and the preview fallback.
    var symbolName: String {
        switch self {
        case .markdown: return "doc.plaintext"
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .text: return "doc.text"
        case .audio: return "waveform"
        case .video: return "play.rectangle"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }
}

nonisolated struct WikiUploadTarget: Identifiable {
    let folder: String
    var id: String { folder }
}

nonisolated struct WikiPreviewTarget: Identifiable, Equatable {
    let path: String
    let name: String
    var id: String { path }
}

nonisolated struct WikiMoveTarget: Identifiable, Equatable {
    let path: String
    let name: String
    let isDirectory: Bool
    var id: String { path }
}

nonisolated enum WikiFileFormat {
    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func relativeDate(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named))
    }
}

// MARK: - Attachment row

/// Shared row content for a non-note file in the tree and on the home screen.
/// The caller owns tap handling and the context menu.
struct WikiAttachmentRowContent: View {
    let attachment: WikiAttachmentSummary
    var level: Int = 0

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) {
            Color.clear
                .frame(
                    width: CGFloat(max(level, 0)) * 22 + (level > 0 ? 8 : 0),
                    height: 0
                )
            Image(systemName: attachment.kind.symbolName)
                .font(.system(size: 14))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.name)
                    .font(WikiStyle.font(15.5))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Text(
                    WikiFileFormat.size(attachment.size)
                        + " · "
                        + WikiFileFormat.relativeDate(attachment.modified)
                )
                .font(WikiStyle.mono(9.5))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            AppSymbol("anthropicon.caretRight", size: 11)
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.45))
        }
        .frame(minHeight: 46)
        .contentShape(.rect)
    }
}

/// Shown when the attachment walk hit its cap (or failed): the tree is showing
/// only part of the vault's non-note files, while the notes stay complete.
struct WikiAttachmentTruncationNotice: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text("部分文件未显示")
            .font(WikiStyle.font(10.5))
            .foregroundStyle(WikiStyle.secondary(scheme))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 6)
    }
}

// MARK: - New folder / rename

nonisolated enum WikiNameAction: Identifiable {
    case newFolder(parent: String)
    case rename(path: String, currentName: String)

    var id: String {
        switch self {
        case let .newFolder(parent): return "new:" + parent
        case let .rename(path, _): return "rename:" + path
        }
    }

    var folder: String {
        switch self {
        case let .newFolder(parent): return parent
        case let .rename(path, _): return WikiPathName.parent(of: path)
        }
    }

    var title: String {
        switch self {
        case .newFolder: return String(localized: "新建文件夹")
        case .rename: return String(localized: "重命名")
        }
    }

    var confirmTitle: String {
        switch self {
        case .newFolder: return String(localized: "创建")
        case .rename: return String(localized: "保存")
        }
    }
}

/// One text field for both "new folder" and "rename", with the duplicate and
/// illegal-character checks shown while typing instead of only after submit.
struct WikiNameSheet: View {
    let model: WikiModel
    let action: WikiNameAction
    let onDone: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var name: String
    @State private var saving = false
    @State private var errorText: String?
    @FocusState private var focused: Bool

    init(model: WikiModel, action: WikiNameAction, onDone: @escaping (String) -> Void) {
        self.model = model
        self.action = action
        self.onDone = onDone
        let initial: String
        if case let .rename(_, currentName) = action {
            initial = currentName
        } else {
            initial = ""
        }
        _name = State(initialValue: initial)
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var ignoring: String? {
        if case let .rename(_, currentName) = action { return currentName }
        return nil
    }

    private var issue: WikiNameIssue? {
        WikiPathName.validate(
            name,
            folder: action.folder,
            existing: model.knownPaths,
            ignoring: ignoring
        )
    }

    private var canSave: Bool {
        !saving && !trimmed.isEmpty && (issue == nil || (ignoring != nil && trimmed == ignoring))
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(action.folder.isEmpty ? String(localized: "库根目录") : action.folder)
                    .font(WikiStyle.mono(11))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)

                TextField(String(localized: "名称"), text: $name)
                    .font(WikiStyle.font(17))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(save)
                    .padding(12)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(WikiStyle.chip(scheme).opacity(0.6))
                    }

                if let issue, !(ignoring != nil && trimmed == ignoring) {
                    Text(issue.message)
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.rose(scheme))
                } else if let errorText {
                    Text(errorText)
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.rose(scheme))
                }

                Spacer(minLength: 0)
            }
            .padding(WikiStyle.inset)
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle(action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action.confirmTitle, action: save)
                        .disabled(!canSave)
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                focused = true
            }
        }
        .appSheetPresentation(.compact)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorText = nil
        Task {
            let result: String?
            switch action {
            case let .newFolder(parent):
                result = await model.createFolder(parent: parent, name: trimmed)
            case let .rename(path, _):
                result = await model.renameItem(path: path, newName: trimmed)
            }
            saving = false
            if let result {
                onDone(result)
                dismiss()
            } else {
                errorText = model.errorMessage ?? String(localized: "操作没有完成，请重试。")
            }
        }
    }
}

// MARK: - Folder picker

/// Flat, indented list of the vault's folders. Moving a folder into itself or
/// one of its own descendants is disabled, as is the folder it already lives in.
struct WikiFolderPickerSheet: View {
    let model: WikiModel
    let sourcePath: String?
    let isDirectory: Bool
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    private var folders: [String] {
        [""] + Array(Set(model.directoryPaths)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    private func isDisabled(_ folder: String) -> Bool {
        guard let sourcePath else { return false }
        if folder == WikiPathName.parent(of: sourcePath) { return true }
        if isDirectory, folder == sourcePath || folder.hasPrefix(sourcePath + "/") {
            return true
        }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(folders, id: \.self) { folder in
                        Button {
                            onPick(folder)
                            dismiss()
                        } label: {
                            HStack(spacing: 8) {
                                Color.clear
                                    .frame(width: CGFloat(max(folder.split(separator: "/").count - 1, 0)) * 18)
                                Image(systemName: folder.isEmpty ? "tray.full" : "folder")
                                    .font(.system(size: 14))
                                    .foregroundStyle(WikiStyle.secondary(scheme))
                                    .frame(width: 20)
                                Text(folder.isEmpty ? String(localized: "库根目录") : WikiPathName.lastComponent(of: folder))
                                    .font(WikiStyle.font(15))
                                    .foregroundStyle(WikiStyle.ink(scheme))
                                    .lineLimit(1)
                                if !folder.isEmpty {
                                    Text(folder)
                                        .font(WikiStyle.mono(9.5))
                                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.6))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                            .opacity(isDisabled(folder) ? 0.35 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(isDisabled(folder))
                        if folder != folders.last {
                            Rectangle()
                                .fill(WikiStyle.hairline(scheme))
                                .frame(height: 0.5)
                        }
                    }
                }
                .padding(.horizontal, WikiStyle.inset)
                .padding(.vertical, 8)
            }
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle(String(localized: "移动到…"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { SheetCloseToolbar { dismiss() } }
        }
        .appSheetPresentation(.compact)
    }
}

// MARK: - Delete confirmation

nonisolated struct WikiDeleteTarget: Identifiable, Equatable {
    let path: String
    let name: String
    let isDirectory: Bool

    var id: String { path }
}

/// Shared delete prompt for notes, attachments and folders. Every delete goes
/// through the connector's batch trash, so the copy promises recoverability.
struct WikiDeleteConfirmation: ViewModifier {
    let model: WikiModel?
    @Binding var target: WikiDeleteTarget?
    @State private var errorText: String?

    private var isPresented: Binding<Bool> {
        Binding(
            get: { target != nil },
            set: { presented in
                if !presented { target = nil }
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                target.map { String(format: String(localized: "删除「%@」？"), $0.name) }
                    ?? String(localized: "删除这个项目？"),
                isPresented: isPresented,
                titleVisibility: .visible,
                presenting: target
            ) { item in
                Button(String(localized: "移到最近删除"), role: .destructive) {
                    guard let model else { return }
                    Task {
                        model.errorMessage = nil
                        _ = await model.delete(path: item.path)
                        if let message = model.errorMessage {
                            errorText = message
                        }
                    }
                }
                Button(String(localized: "取消"), role: .cancel) { target = nil }
            } message: { _ in
                Text("项目会移到「最近删除」，可以随时恢复。")
            }
            .popupHaptic(target != nil)
            .alert(
                String(localized: "删除失败"),
                isPresented: Binding(
                    get: { errorText != nil },
                    set: { presented in
                        if !presented {
                            errorText = nil
                            model?.errorMessage = nil
                        }
                    }
                )
            ) {
                Button(String(localized: "好"), role: .cancel) {}
            } message: {
                Text(errorText ?? "")
            }
    }
}

extension View {
    func wikiDeleteConfirmation(
        model: WikiModel?,
        target: Binding<WikiDeleteTarget?>
    ) -> some View {
        modifier(WikiDeleteConfirmation(model: model, target: target))
    }
}

// MARK: - Upload sheet

/// Pick from Photos or Files, then watch each file upload on its own row.
/// The model owns the tasks, so dismissing this sheet does not cancel them.
struct WikiUploadSheet: View {
    let model: WikiModel
    let folder: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showsFileImporter = false
    @State private var pickerError: String?
    @State private var isLoadingFiles = false

    private var items: [WikiUploadItem] {
        model.uploadItems.filter { $0.folder == folder }
    }

    private var folderLabel: String {
        folder.isEmpty ? String(localized: "库根目录") : folder
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                pickers
                if let pickerError {
                    Text(pickerError)
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.rose(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, WikiStyle.inset)
                        .padding(.top, 6)
                }
                list
            }
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle(String(localized: "上传文件"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                if !items.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "清理已完成")) {
                            model.clearFinishedUploads()
                        }
                        .disabled(items.allSatisfy { $0.state.isActive })
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                loadFiles(urls)
            case let .failure(error):
                pickerError = error.localizedDescription
            }
        }
        .onChange(of: photoItems) { _, newValue in
            loadPhotos(newValue)
        }
        .appSheetPresentation(.expanded)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("上传到")
                .font(WikiStyle.font(11))
                .foregroundStyle(WikiStyle.secondary(scheme))
            Text(folderLabel)
                .font(WikiStyle.font(15, weight: .medium))
                .foregroundStyle(WikiStyle.ink(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, WikiStyle.inset)
        .padding(.vertical, 12)
    }

    private var pickers: some View {
        HStack(spacing: 10) {
            PhotosPicker(
                selection: $photoItems,
                maxSelectionCount: 20,
                matching: .images
            ) {
                pickerLabel(String(localized: "从相册选择"), symbol: "photo.on.rectangle")
            }
            .disabled(isLoadingFiles)

            Button {
                showsFileImporter = true
            } label: {
                pickerLabel(String(localized: "从文件选择"), symbol: "folder")
            }
            .buttonStyle(.plain)
            .disabled(isLoadingFiles)
        }
        .padding(.horizontal, WikiStyle.inset)
        .padding(.bottom, 10)
    }

    private func pickerLabel(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
            Text(title)
                .font(WikiStyle.font(13, weight: .medium))
        }
        .foregroundStyle(WikiStyle.ink(scheme))
        .frame(maxWidth: .infinity, minHeight: 42)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(WikiStyle.chip(scheme).opacity(0.7))
        }
        .contentShape(.rect)
    }

    @ViewBuilder private var list: some View {
        if items.isEmpty {
            VStack(spacing: 12) {
                Spacer(minLength: 0)
                WikiBlankSheetMark(scheme: scheme)
                Text(isLoadingFiles ? String(localized: "正在读取文件…") : String(localized: "还没有选择文件"))
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        uploadRow(item)
                        Rectangle()
                            .fill(WikiStyle.hairline(scheme))
                            .frame(height: 0.5)
                    }
                }
                .padding(.horizontal, WikiStyle.inset)
                .padding(.bottom, 24)
            }
        }
    }

    private func uploadRow(_ item: WikiUploadItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: WikiFileKind(name: item.name).symbolName)
                    .font(.system(size: 14))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(width: 20)
                Text(item.name)
                    .font(WikiStyle.font(14))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let progress = item.progress {
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .font(WikiStyle.mono(10))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                } else {
                    Text(stateText(item.state))
                        .font(WikiStyle.font(11))
                        .foregroundStyle(stateColor(item.state))
                }
            }

            if let progress = item.progress {
                ProgressView(value: progress)
                    .tint(WikiStyle.accent)
            }

            actions(item)
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(item.name)，\(stateText(item.state))"))
    }

    @ViewBuilder private func actions(_ item: WikiUploadItem) -> some View {
        switch item.state {
        case .waiting, .done:
            EmptyView()
        case .uploading:
            rowButton(String(localized: "取消"), destructive: true) {
                model.cancelUpload(item.id)
            }
        case let .failed(message):
            Text(message)
                .font(WikiStyle.font(11))
                .foregroundStyle(WikiStyle.rose(scheme))
            HStack(spacing: 14) {
                rowButton(String(localized: "重试")) {
                    model.retryUpload(item.id)
                }
                rowButton(String(localized: "移除"), destructive: true) {
                    model.dismissUpload(item.id)
                }
            }
        case .conflict:
            Text("同名文件已存在。")
                .font(WikiStyle.font(11))
                .foregroundStyle(WikiStyle.amber(scheme))
            HStack(spacing: 14) {
                rowButton(String(localized: "保留两者")) {
                    model.keepBothForUpload(item.id)
                }
                rowButton(String(localized: "取消"), destructive: true) {
                    model.dismissUpload(item.id)
                }
            }
        case .cancelled:
            HStack(spacing: 14) {
                rowButton(String(localized: "重试")) {
                    model.retryUpload(item.id)
                }
                rowButton(String(localized: "移除"), destructive: true) {
                    model.dismissUpload(item.id)
                }
            }
        }
    }

    private func rowButton(
        _ title: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            Text(title)
                .font(WikiStyle.font(12, weight: .medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(destructive ? WikiStyle.rose(scheme) : WikiStyle.blue(scheme))
        .frame(minHeight: 28)
    }

    private func stateText(_ state: WikiUploadItem.State) -> String {
        switch state {
        case .waiting: return String(localized: "等待上传")
        case .uploading: return String(localized: "正在上传")
        case .failed: return String(localized: "上传失败")
        case .conflict: return String(localized: "同名文件")
        case .done: return String(localized: "已上传")
        case .cancelled: return String(localized: "已取消")
        }
    }

    private func stateColor(_ state: WikiUploadItem.State) -> Color {
        switch state {
        case .failed, .conflict: return WikiStyle.rose(scheme)
        case .done: return WikiStyle.green(scheme)
        case .cancelled: return WikiStyle.secondary(scheme)
        case .waiting, .uploading: return WikiStyle.secondary(scheme)
        }
    }

    private func loadPhotos(_ selection: [PhotosPickerItem]) {
        guard !selection.isEmpty else { return }
        isLoadingFiles = true
        pickerError = nil
        Task {
            var files: [WikiUploadFile] = []
            let stamp = Self.timestamp()
            for (index, item) in selection.enumerated() {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        continue
                    }
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let suffix = index == 0 ? "" : " \(index + 1)"
                    files.append(
                        WikiUploadFile(
                            name: "照片 \(stamp)\(suffix).\(ext)",
                            data: data
                        )
                    )
                } catch {
                    pickerError = error.localizedDescription
                }
            }
            isLoadingFiles = false
            photoItems = []
            if !files.isEmpty {
                model.enqueueUploads(files, folder: folder)
            }
        }
    }

    private func loadFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isLoadingFiles = true
        pickerError = nil
        Task {
            var files: [WikiUploadFile] = []
            let stamp = Self.timestamp()
            var usedNames = Set<String>()
            for url in urls {
                let accessing = url.startAccessingSecurityScopedResource()
                defer {
                    if accessing { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    if let size, size > WikiUploadLimits.maxFileSize {
                        pickerError = String(
                            format: String(localized: "「%@」超过 100 MB，无法上传。"),
                            url.lastPathComponent
                        )
                        continue
                    }
                    // Large files must not block the main thread while the
                    // sheet animates; the security scope stays open until the
                    // read finishes.
                    let data = try await Task.detached(priority: .userInitiated) {
                        try Data(contentsOf: url)
                    }.value
                    files.append(
                        WikiUploadFile(
                            name: Self.uniquePickName(
                                for: url.lastPathComponent,
                                stamp: stamp,
                                used: &usedNames
                            ),
                            data: data
                        )
                    )
                } catch {
                    pickerError = error.localizedDescription
                }
            }
            isLoadingFiles = false
            if !files.isEmpty {
                model.enqueueUploads(files, folder: folder)
            }
        }
    }

    /// Only genuinely repeated names in one pick get a counter; differently
    /// named files keep their names.
    private static func uniquePickName(
        for rawName: String,
        stamp: String,
        used: inout Set<String>
    ) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "文件 \(stamp)" : trimmed
        let parts = WikiPathName.splitExtension(base)
        var candidate = base
        var counter = 2
        while used.contains(candidate.lowercased()) {
            candidate = parts.extension.isEmpty
                ? "\(parts.base) \(counter)"
                : "\(parts.base) \(counter).\(parts.extension)"
            counter += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
