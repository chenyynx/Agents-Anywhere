import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Attachment picker for the note editor: choose from Photos or Files, upload
/// into the vault, then hand the editor the Markdown to insert.
///
/// Uploads run one file at a time through `WikiModel.uploadForEditor`, which
/// creates the target folder and resolves name clashes (`名字 2.ext`); the
/// returned vault-relative path is what goes into the Markdown, so inserted
/// links keep working even when the upload renamed the file.
struct WikiAttachmentPicker: View {
    let model: WikiModel
    let folder: String
    var onInsert: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showsFileImporter = false
    @State private var isBusy = false
    @State private var errorText: String?

    init(
        model: WikiModel,
        folder: String = "附件",
        onInsert: @escaping (String) -> Void
    ) {
        self.model = model
        self.folder = folder
        self.onInsert = onInsert
    }

    private var folderLabel: String {
        folder.isEmpty ? String(localized: "库根目录") : folder
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                header
                pickers
                if isBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在上传")
                            .font(WikiStyle.font(13))
                            .foregroundStyle(WikiStyle.secondary(scheme))
                    }
                    .padding(.horizontal, WikiStyle.inset)
                }
                if let errorText {
                    Text(errorText)
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.rose(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, WikiStyle.inset)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle(String(localized: "上传文件"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { SheetCloseToolbar { dismiss() } }
        }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                importFiles(urls)
            case let .failure(error):
                errorText = error.localizedDescription
            }
        }
        .onChange(of: photoItems) { _, selection in
            importPhotos(selection)
        }
        .appSheetPresentation(.compact)
        .interactiveDismissDisabled(isBusy)
    }

    // MARK: - Chrome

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
            .disabled(isBusy)

            Button {
                showsFileImporter = true
            } label: {
                pickerLabel(String(localized: "从文件选择"), symbol: "folder")
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
        }
        .padding(.horizontal, WikiStyle.inset)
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
        .opacity(isBusy ? 0.45 : 1)
    }

    // MARK: - Photos

    private func importPhotos(_ selection: [PhotosPickerItem]) {
        guard !selection.isEmpty, !isBusy else { return }
        isBusy = true
        errorText = nil
        Task {
            var files: [WikiUploadFile] = []
            var readError: String?
            let stamp = Self.timestamp()
            for (index, item) in selection.enumerated() {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        continue
                    }
                    if !WikiUploadPlan.isValid(size: data.count) {
                        readError = String(
                            format: String(localized: "「%@」超过 100 MB，无法上传。"),
                            "照片 \(stamp)"
                        )
                        continue
                    }
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let suffix = index == 0 ? "" : " \(index + 1)"
                    files.append(
                        WikiUploadFile(
                            name: WikiPathName.editorSafeName("照片 \(stamp)\(suffix).\(ext)"),
                            data: data
                        )
                    )
                } catch {
                    readError = error.localizedDescription
                }
            }
            photoItems = []
            if files.isEmpty {
                isBusy = false
                errorText = readError ?? String(localized: "上传失败")
                return
            }
            await upload(files, earlierError: readError)
        }
    }

    // MARK: - Files

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !isBusy else { return }
        isBusy = true
        errorText = nil
        Task {
            var files: [WikiUploadFile] = []
            var readError: String?
            for url in urls {
                let accessing = url.startAccessingSecurityScopedResource()
                defer {
                    if accessing { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    if let size, size > WikiUploadLimits.maxFileSize {
                        readError = String(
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
                            name: WikiPathName.editorSafeName(url.lastPathComponent),
                            data: data
                        )
                    )
                } catch {
                    readError = error.localizedDescription
                }
            }
            if files.isEmpty {
                isBusy = false
                errorText = readError ?? String(localized: "上传失败")
                return
            }
            await upload(files, earlierError: readError)
        }
    }

    // MARK: - Upload

    private func upload(_ files: [WikiUploadFile], earlierError: String?) async {
        var markdown: [String] = []
        var failureCount = 0
        var firstError: String?

        for file in files {
            if Task.isCancelled { break }
            if let path = await model.uploadForEditor(file, folder: folder) {
                markdown.append(insertion(for: path, fallbackName: file.name))
            } else {
                failureCount += 1
                if firstError == nil { firstError = model.errorMessage }
            }
        }

        isBusy = false
        // Successful files still belong in the note; a failed sibling must not
        // discard them.
        for value in markdown {
            onInsert(value)
        }

        if markdown.isEmpty || failureCount > 0 {
            errorText = firstError ?? earlierError ?? String(localized: "上传失败")
        } else {
            dismiss()
        }
    }

    private func insertion(for path: String, fallbackName: String) -> String {
        let name = (path as NSString).lastPathComponent
        let displayName = name.isEmpty ? fallbackName : name
        if WikiFileKind(name: displayName).isImage {
            return WikiMarkdownEditing.imageMarkdown(path: path, alt: displayName)
        }
        return WikiMarkdownEditing.fileLinkMarkdown(path: path, name: displayName)
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
