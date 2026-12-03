import SwiftUI

/// The official Changes panel: a large sheet over the chat, opened by the
/// end-of-turn Diff pill. It shows the session workspace's branch diff
/// (`V2SessionChanges`), not the pill's per-tool counts; those answer two
/// different questions and the official app keeps them separate too.
struct SessionChangesSheet: View {
    let chat: SessionChatModel

    @State private var changes: SessionChangesModel
    @Environment(\.dismiss) private var dismiss

    init(chat: SessionChatModel) {
        self.chat = chat
        let repository = chat.repository
        let sessionID = chat.session.id
        _changes = State(initialValue: SessionChangesModel {
            try await repository.changes(sessionId: sessionID)
        })
    }

    var body: some View {
        NavigationStack {
            Group {
                switch changes.phase {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    failureState(message)
                case let .loaded(payload):
                    loadedState(payload)
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    changesTitle
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        AppSymbol("xmark", size: 15)
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(String(localized: "关闭"))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
        .task { await changes.reload() }
    }

    /// Official `DiffChangesPageTitle`: the title IS the summary
    /// ("N files changed +A −D"), not the word "Changes".
    @ViewBuilder private var changesTitle: some View {
        switch changes.phase {
        case let .loaded(payload):
            HStack(spacing: 8) {
                Text(String(localized: "\(payload.fileCount) 个文件已变更"))
                    .font(.system(size: 15, weight: .semibold))
                if payload.added > 0 || payload.removed > 0 {
                    DiffCountLabel(added: payload.added, removed: payload.removed)
                }
            }
        default:
            Text(String(localized: "Changes"))
                .font(.system(size: 15, weight: .semibold))
        }
    }

    @ViewBuilder private func loadedState(_ payload: V2SessionChanges) -> some View {
        if !payload.isGit {
            emptyState(
                icon: "arrow.triangle.branch",
                title: String(localized: "当前工作区不是 Git 仓库"),
                message: String(localized: "变更页只能读取 Git 工作区的 diff。")
            )
        } else if payload.isEmpty {
            emptyState(
                icon: "checkmark.circle",
                title: String(localized: "工作区没有差异"),
                message: String(localized: "当前工作区相对比较基线没有文件差异。")
            )
        } else {
            changeList(payload)
        }
    }

    private func changeList(_ payload: V2SessionChanges) -> some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(payload.files) { file in
                    ChangesFileSection(file: file)
                        .id("\(changes.revision)-\(file.path)")
                }
                if payload.truncated {
                    Text(String(localized: "变更过多，仅显示前面这些文件。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
            .padding(.bottom, 24)
        }
    }


    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failureState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.secondary)
            Text(String(localized: "无法读取变更"))
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "重试")) {
                Task { await changes.reload() }
            }
            .buttonStyle(.bordered)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - File section

private struct ChangesFileSection: View {
    let file: V2FileDiff

    @State private var lines: [TimelineDiff.Line]
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var diffFontSize: CGFloat = 12

    init(file: V2FileDiff) {
        self.file = file
        // Parse once per file (the section's identity is its path): the
        // patch can be large, and re-parsing it on every body pass would make
        // scrolling the sheet O(lines) per frame. Git's file metadata lines
        // are the header's job; rendering them as context rows would be noise.
        let parsed = file.binary || file.patch.isEmpty
            ? []
            : TimelineDiff(Self.cleaned(file.patch)).lines.filter {
                $0.kind != .file && $0.kind != .annotation
            }
        _lines = State(initialValue: parsed)
    }

    private static let headerPrefixes = [
        "diff --git ", "index ", "--- ", "+++ ",
        "new file mode ", "deleted file mode ", "similarity index ",
        "rename from ", "rename to ", "old mode ", "new mode ",
    ]

    /// Drop git's file-header lines, but only outside hunks: inside a hunk a
    /// removed line may itself begin with `--` (rendered `--- …`).
    private static func cleaned(_ patch: String) -> String {
        var inHunk = false
        var kept: [String] = []
        for line in patch.components(separatedBy: "\n") {
            if line.hasPrefix("@@") {
                inHunk = true
                kept.append(line)
                continue
            }
            if line.hasPrefix("diff --git ") {
                inHunk = false
                continue
            }
            if !inHunk, headerPrefixes.contains(where: { line.hasPrefix($0) }) {
                continue
            }
            kept.append(line)
        }
        // `components(separatedBy:)` yields an empty final segment for the
        // trailing newline; TimelineDiff renders it as a numbered blank row.
        if kept.last == "" { kept.removeLast() }
        return kept.joined(separator: "\n")
    }

    var body: some View {
        Section {
            if file.binary {
                Text(String(localized: "二进制文件，无法预览。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else if lines.isEmpty {
                Text(String(localized: "没有可显示的文本差异。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(lines) { line in
                        ChangesDiffLineRow(line: line,
                                           fontSize: diffFontSize,
                                           colorScheme: colorScheme)
                    }
                }
            }
            if file.truncated {
                Text(String(localized: "该文件的差异过大，已截断。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        } header: {
            ChangesFileHeader(file: file)
        }
    }
}

private struct ChangesFileHeader: View {
    let file: V2FileDiff
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 8) {
            // Official DiffChangesHeaderIcon is a file-type icon, not a
            // status pencil/plus; the status is the text badge on the right.
            Image(fileIcon)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.path)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if file.isRenamed, let oldPath = file.oldPath {
                    Text(oldPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            statusBadge
            if file.added > 0 || file.removed > 0 {
                DiffCountLabel(added: file.added, removed: file.removed)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1 / max(displayScale, 1))
        }
    }

    /// AA's Lucide file artwork by extension (same grouping `AppFileSymbol`
    /// uses for the Files page), not a status glyph.
    private var fileIcon: String {
        let ext = file.path.lowercased().split(separator: ".").last.map(String.init) ?? ""
        if ["png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "ico"].contains(ext) {
            return "aa-ImageFile"
        }
        if ["zip", "tar", "gz", "7z", "rar"].contains(ext) { return "aa-FileArchive" }
        if ["mp3", "wav", "ogg", "aac", "m4a"].contains(ext) { return "aa-FileAudio" }
        if ["mp4", "mov", "webm", "avi"].contains(ext) { return "aa-FileVideo" }
        if ["csv", "xlsx", "xls"].contains(ext) { return "aa-FileSpreadsheet" }
        if ["diff", "patch"].contains(ext) { return "aa-FileDiff" }
        if ["ts", "tsx", "js", "jsx", "json", "py", "rs", "go", "java", "c", "cpp",
            "h", "css", "html", "vue", "sh", "yaml", "yml", "toml", "swift"].contains(ext) {
            return "aa-FileCode"
        }
        if ["md", "mdx", "txt", "log", "pdf"].contains(ext) { return "aa-FileText" }
        return "aa-File"
    }

    private var statusBadge: some View {
        Text(statusLabel)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(foreground.opacity(0.12)))
    }

    private var statusLabel: String {
        switch file.status {
        case "added": String(localized: "新增")
        case "deleted": String(localized: "删除")
        case "renamed": String(localized: "重命名")
        default: String(localized: "修改")
        }
    }

    private var foreground: Color {
        switch file.status {
        case "added": CodePageTheme.diffIndicatorAddText.resolved(for: colorScheme)
        case "deleted": CodePageTheme.diffIndicatorRemoveText.resolved(for: colorScheme)
        default: .secondary
        }
    }
}

// MARK: - Diff rows

private struct ChangesDiffLineRow: View {
    let line: TimelineDiff.Line
    let fontSize: CGFloat
    let colorScheme: ColorScheme

    var body: some View {
        if line.kind == .hunk || line.kind == .annotation {
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .font(.system(size: fontSize, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: lineHeight)
        } else {
            HStack(alignment: .top, spacing: 4) {
                Text(verbatim: number(line.kind == .add ? nil : line.oldLine))
                    .frame(width: gutterWidth, alignment: .trailing)
                Text(verbatim: number(line.kind == .delete ? nil : line.newLine))
                    .frame(width: gutterWidth, alignment: .trailing)
                Text(verbatim: sign)
                    .frame(width: signWidth, alignment: .leading)
                Text(verbatim: line.text.isEmpty ? " " : line.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: fontSize, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(minHeight: lineHeight)
            .background(fill)
            .overlay(alignment: .leading) {
                if let bar = bar {
                    Rectangle()
                        .fill(bar)
                        .frame(width: 2)
                }
            }
        }
    }

    private var lineHeight: CGFloat { max(16, fontSize + 6) }
    private var gutterWidth: CGFloat { max(18, fontSize * 1.7) }
    private var signWidth: CGFloat { max(8, fontSize * 0.62) }

    private var sign: String {
        switch line.kind {
        case .add: "+"
        case .delete: "−"
        default: " "
        }
    }

    private var fill: Color {
        switch line.kind {
        case .add: CodePageTheme.diffLineAdd.resolved(for: colorScheme).opacity(0.125)
        case .delete: CodePageTheme.diffLineRemove.resolved(for: colorScheme).opacity(0.125)
        default: .clear
        }
    }

    private var bar: Color? {
        switch line.kind {
        case .add: CodePageTheme.diffLineAdd.resolved(for: colorScheme)
        case .delete: CodePageTheme.diffLineRemove.resolved(for: colorScheme)
        default: nil
        }
    }

    private func number(_ value: Int?) -> String {
        value.map(String.init) ?? ""
    }
}

private struct DiffCountLabel: View {
    let added: Int
    let removed: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            if added > 0 {
                Text(verbatim: "+\(added)")
                    .foregroundStyle(CodePageTheme.diffIndicatorAddText.resolved(for: colorScheme))
            }
            if removed > 0 {
                Text(verbatim: "−\(removed)")
                    .foregroundStyle(CodePageTheme.diffIndicatorRemoveText.resolved(for: colorScheme))
            }
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
    }
}
