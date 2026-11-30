import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Wiki's attachment picker is the same sheet as the chat composer's
/// "添加到会话": camera + recents + add-file + the black bottom action.
/// Only the chat-only rows (model, permission, connector, takeover) are
/// hidden; the upload result becomes Markdown in the note.
struct WikiAttachmentPicker: View {
    let model: WikiModel
    let folder: String
    var onInsert: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showsPhotos = false
    @State private var showsFiles = false
    @State private var showsCamera = false
    @State private var errorText: String?
    @State private var isWorking = false

    private var canAttach: Bool { !isWorking }

    var body: some View {
        AddToChatSheet(
            settings: ConversationSettings(),
            onPhotos: { showsPhotos = true },
            onFiles: { showsFiles = true },
            onCamera: { showsCamera = true },
            onRecentPhotos: { payloads in
                Task { await upload(payloads.map(Self.photoFile)) }
            },
            maxPhotoSelection: 20,
            canAttach: canAttach,
            canSelectModel: false,
            canSelectPermission: false,
            title: String(localized: "添加到笔记"),
            showsSessionOptions: false,
            dismissAfterRecentPhotos: false
        )
        .disabled(isWorking)
        .photosPicker(
            isPresented: $showsPhotos,
            selection: $photoItems,
            maxSelectionCount: 20,
            matching: .images
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadPhotos(items) }
        }
        .fileImporter(
            isPresented: $showsFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                Task { await loadFiles(urls) }
            case let .failure(error):
                errorText = error.localizedDescription
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraPicker { image in
                showsCamera = false
                guard let data = image.jpegData(compressionQuality: 0.9) else {
                    errorText = String(localized: "上传失败")
                    return
                }
                Task {
                    await upload([
                        WikiUploadFile(
                            name: WikiPathName.editorSafeName(
                                "照片 \(Self.timestamp()).jpg"
                            ),
                            data: data
                        )
                    ])
                }
            }
            .ignoresSafeArea()
        }
        .alert(String(localized: "上传失败"), isPresented: errorBinding) {
            Button(String(localized: "OK"), role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - Photos

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        photoItems = []
        let stamp = Self.timestamp()
        var files: [WikiUploadFile] = []
        for (index, item) in items.enumerated() {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    continue
                }
                guard WikiUploadPlan.isValid(size: data.count) else {
                    errorText = String(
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
                errorText = error.localizedDescription
            }
        }
        if files.isEmpty {
            return
        }
        await upload(files)
    }

    private static func photoFile(_ data: Data) -> WikiUploadFile {
        // Recent-photo batches share one timestamp; the random suffix keeps
        // two same-second picks from fighting over one name.
        let suffix = UUID().uuidString.prefix(4)
        return WikiUploadFile(
            name: WikiPathName.editorSafeName("照片 \(timestamp())-\(suffix).jpg"),
            data: data
        )
    }

    // MARK: - Files

    private func loadFiles(_ urls: [URL]) async {
        var files: [WikiUploadFile] = []
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                if let size, size > WikiUploadLimits.maxFileSize {
                    errorText = String(
                        format: String(localized: "「%@」超过 100 MB，无法上传。"),
                        url.lastPathComponent
                    )
                    continue
                }
                // Large files must not block the main thread while the sheet
                // animates; the security scope stays open until the read ends.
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
                errorText = error.localizedDescription
            }
        }
        if files.isEmpty {
            return
        }
        await upload(files)
    }

    // MARK: - Upload

    private func upload(_ files: [WikiUploadFile]) async {
        guard !isWorking else { return }
        isWorking = true
        errorText = nil
        var markdown: [String] = []
        var firstError: String?

        for file in files {
            if Task.isCancelled { break }
            if let path = await model.uploadForEditor(file, folder: folder) {
                markdown.append(insertion(for: path, fallbackName: file.name))
            } else if firstError == nil {
                firstError = model.errorMessage
            }
        }

        isWorking = false
        for value in markdown {
            onInsert(value)
        }

        if let firstError {
            errorText = firstError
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

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
