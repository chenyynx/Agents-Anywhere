import SwiftUI

/// The official Changes panel: a large sheet over the chat, opened by the
/// end-of-turn Diff pill. It shows the session workspace's branch diff
/// (`V2SessionChanges`), not the pill's per-tool counts; those answer two
/// different questions and the official app keeps them separate too.
struct SessionChangesSheet: View {
    let chat: SessionChatModel

    @State private var changes: SessionChangesModel
    @State private var showsCommitList = false
    /// The out-of-repo group's fold. Open by default so nothing is missed;
    /// kept across scope switches while the sheet is up.
    @State private var outsideCollapsed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    /// `turnId` is the turn the end-of-turn band summarized; "本轮编辑" reads
    /// that turn. Nil (no band) falls back to the server's newest turn.
    init(chat: SessionChatModel, turnId: V2TurnID? = nil) {
        self.chat = chat
        let repository = chat.repository
        let sessionID = chat.session.id
        _changes = State(initialValue: SessionChangesModel(
            load: { query in try await repository.changes(sessionId: sessionID, query: query) },
            loadScopes: { await repository.changeScopes(sessionId: sessionID) },
            currentTurnId: turnId
        ))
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
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        AppSymbol("xmark", size: 20)
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(String(localized: "关闭"))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
        .task { await changes.open() }
        .sheet(isPresented: $showsCommitList) {
            DiffCommitList(scopes: changes.scopes, selected: selectedCommitSHA) { commit in
                showsCommitList = false
                Task { await changes.select(.commit(commit)) }
            }
        }
    }

    private var selectedCommitSHA: String? {
        if case let .commit(commit)? = changes.selection { return commit.sha }
        return nil
    }

    /// Official `DiffChangesPageTitle`: the title IS the summary
    /// ("N files changed +A −D"), not the word "Changes". With scopes
    /// available it is also the official `DiffScopeTitle`: the same summary
    /// carrying the `ScopeMenu` (visual inferred; no official frame yet).
    @ViewBuilder private var changesTitle: some View {
        if changes.showsMenu {
            Menu {
                scopeMenu
            } label: {
                // Two lines, like a Picker showing its value: the summary,
                // then the current scope where the switch lives, so it stays
                // in view while the list scrolls (visual inferred).
                VStack(spacing: 1) {
                    titleText
                        .foregroundStyle(.primary)
                    HStack(spacing: 3) {
                        Text(Self.scopeName(changes))
                            .font(SettingsStyle.text(12))
                            .lineLimit(1)
                        // Official menu affordance (as the Devices filter
                        // menu): anthropicon.caretDown, not the Lucide chevron.
                        // Local 10x6 frame: the official .small (13x8) is drawn
                        // beside 15pt text and reads heavy beside this 12pt line.
                        Image("anthropicon.caretDown")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 10, height: 6)
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(SettingsStyle.secondary(colorScheme))
                }
            }
            .accessibilityHint(String(localized: "切换变更范围，当前：\(Self.scopeName(changes))"))
        } else {
            titleText
        }
    }

    /// The summary of the newest loaded payload (kept while the next scope
    /// loads), or the plain word before the first load.
    @ViewBuilder private var titleText: some View {
        if let payload = changes.lastLoaded {
            summary(payload)
        } else {
            Text(String(localized: "Changes"))
                .font(.system(size: 15, weight: .semibold))
        }
    }

    private func summary(_ payload: V2SessionChanges) -> some View {
        HStack(spacing: 8) {
            Text(String(localized: "\(payload.fileCount) 个文件已变更"))
                .font(.system(size: 15, weight: .semibold))
            if payload.added > 0 || payload.removed > 0 {
                DiffCountLabel(added: payload.added, removed: payload.removed)
            }
        }
    }

    /// Official `ScopeMenu { base, head, commit, commitsRow }`, as the
    /// connector's ready-made options plus the commit row.
    @ViewBuilder private var scopeMenu: some View {
        Section {
            ForEach(changes.menuOptions) { option in
                Button {
                    Task { await changes.select(.option(option)) }
                } label: {
                    if changes.isSelected(option) {
                        Label(Self.optionName(option.id), systemImage: "checkmark")
                    } else {
                        Text(Self.optionName(option.id))
                    }
                }
            }
        }
        if let latest = changes.latestTurn {
            // M4b part 2: one turn's own edits, read from the session's
            // timeline rather than git (wording fixed 2026-12-04).
            Section {
                Button {
                    Task { await changes.select(.turn(latest)) }
                } label: {
                    if changes.isSelected(latest) {
                        Label(String(localized: "本轮编辑"), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "本轮编辑"))
                    }
                }
                if !changes.olderTurns.isEmpty {
                    Menu(String(localized: "更早的回合")) {
                        ForEach(changes.olderTurns) { turn in
                            Button {
                                Task { await changes.select(.turn(turn)) }
                            } label: {
                                if changes.isSelected(turn) {
                                    Label(Self.turnName(turn), systemImage: "checkmark")
                                } else {
                                    Text(Self.turnName(turn))
                                }
                            }
                        }
                    }
                }
            }
        }
        if !changes.scopes.commits.isEmpty {
            Section {
                Button {
                    showsCommitList = true
                } label: {
                    if let sha = selectedCommitSHA {
                        Label(String(localized: "提交 \(String(sha.prefix(7)))…"), systemImage: "checkmark")
                    } else {
                        Text(String(localized: "选择提交…"))
                    }
                }
            }
        }
    }

    static func optionName(_ id: String) -> String {
        switch id {
        case "all": String(localized: "全部变更")
        case "ownEdits": String(localized: "未提交的编辑")
        case "pushedCommits": String(localized: "已推送的提交")
        default: id
        }
    }

    static func scopeName(_ model: SessionChangesModel) -> String {
        switch model.selection {
        case nil: optionName("all")
        case let .option(option): optionName(option.id)
        case let .commit(commit): String(localized: "提交 \(commit.shortSha)")
        case let .turn(turn):
            turn.id == model.latestTurn?.id
                ? String(localized: "本轮编辑")
                : String(localized: "回合 · \(turnName(turn))")
        }
    }

    /// An earlier turn's menu label: when it last edited, and how many files.
    static func turnName(_ turn: V2SessionChangeScopes.Turn) -> String {
        if let time = turnTime(turn.endedAt ?? turn.startedAt) {
            return String(localized: "\(time) · \(turn.fileCount) 个文件")
        }
        return String(localized: "\(turn.fileCount) 个文件")
    }

    /// Server timestamps carry microseconds; the plain ISO parser rejects them.
    private static let fractionalParser: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser
    }()
    private static let plainParser = ISO8601DateFormatter()

    static func turnTime(_ iso: String?) -> String? {
        guard let iso else { return nil }
        guard let date = fractionalParser.date(from: iso) ?? plainParser.date(from: iso) else {
            return nil
        }
        return date.formatted(.relative(presentation: .named))
    }

    /// The official source annotation (`ownEdits` / `pushedCommits` /
    /// `pushedCommitsAndOwnEdits`), worded for what AA's mapping actually
    /// reads: `all` is the fork point to the worktree, so it also holds
    /// commits not pushed yet — the official "only pushed commits and
    /// Claude's edits" wording would overclaim.
    private var sourceNote: String? {
        switch changes.source {
        case "pushedCommitsAndOwnEdits":
            if changes.defaultIsWorktreeOnly {
                return String(localized: "仅显示尚未提交的编辑。")
            }
            if let base = changes.scopes.baseRef {
                return String(localized: "显示本分支相对 \(base) 的提交和尚未提交的编辑。")
            }
            return String(localized: "显示本分支的提交和尚未提交的编辑。")
        case "ownEdits":
            return String(localized: "仅显示尚未提交的编辑。")
        case "pushedCommits":
            if let upstream = changes.scopes.upstream {
                return String(localized: "仅显示已推送到 \(upstream) 的提交。")
            }
            return String(localized: "仅显示已推送的提交。")
        case "commit":
            return String(localized: "仅显示这个提交相对其父提交的改动。")
        case "turn":
            return String(localized: "仅显示这一轮里会话自己编辑的文件，按每次编辑拼接，不含之后的改动。")
        default:
            return nil
        }
    }

    /// The note over a loaded list. The default and "未提交" views also list
    /// the session's out-of-repo files (M4b part 1, `outsideRepo`), which are
    /// not git edits: "尚未提交" says nothing about them, so the note names
    /// what each part shows. Other sources never carry outside files.
    private func listNote(for payload: V2SessionChanges) -> String? {
        let hasOutside = payload.files.contains { $0.outsideRepo == true }
        guard hasOutside,
              changes.source == "pushedCommitsAndOwnEdits" || changes.source == "ownEdits"
        else { return sourceNote }
        let hasRepo = payload.files.contains { $0.outsideRepo != true }
        guard hasRepo else {
            return String(localized: "仓库内没有改动，以下是本会话在仓库外改过的文件。")
        }
        if changes.source == "ownEdits" || changes.defaultIsWorktreeOnly {
            return String(localized: "仓库内显示尚未提交的编辑，仓库外显示本会话的改动。")
        }
        if let base = changes.scopes.baseRef {
            return String(localized: "仓库内显示本分支相对 \(base) 的提交和尚未提交的编辑，仓库外显示本会话的改动。")
        }
        return String(localized: "仓库内显示本分支的提交和尚未提交的编辑，仓库外显示本会话的改动。")
    }

    @ViewBuilder private func sourceNoteRow(_ payload: V2SessionChanges) -> some View {
        if let note = listNote(for: payload) {
            // Same face, size and grey as the Settings card footer.
            Text(note)
                .font(SettingsStyle.text(12))
                .foregroundStyle(SettingsStyle.secondary(colorScheme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
    }

    private func outsideGroupHeader(count: Int) -> some View {
        Button {
            outsideCollapsed.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(String(localized: "仓库外 · \(count) 个文件"))
                    .font(SettingsStyle.text(13))
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(outsideCollapsed ? -90 : 0))
            }
            .foregroundStyle(SettingsStyle.secondary(colorScheme))
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(outsideCollapsed
            ? String(localized: "已折叠") : String(localized: "已展开"))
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
                title: changes.source == "turn"
                    ? String(localized: "这一轮没有可显示的改动")
                    : String(localized: "工作区没有差异"),
                message: sourceNote ?? String(localized: "当前工作区相对比较基线没有文件差异。"),
                footnote: { outsideNote(payload) }
            )
        } else {
            changeList(payload)
        }
    }

    private func changeList(_ payload: V2SessionChanges) -> some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                sourceNoteRow(payload)
                let repoFiles = payload.files.filter { $0.outsideRepo != true }
                let outsideFiles = payload.files.filter { $0.outsideRepo == true }
                ForEach(repoFiles) { file in
                    ChangesFileSection(file: file)
                        .id("\(changes.revision)-\(file.path)")
                }
                // Out-of-repo files (M4b part 1) go last, under a header that
                // folds them away. A list of only those has nothing to fold
                // them away from, so it gets no header.
                if !outsideFiles.isEmpty, !repoFiles.isEmpty {
                    outsideGroupHeader(count: outsideFiles.count)
                }
                if !outsideCollapsed || repoFiles.isEmpty {
                    ForEach(outsideFiles) { file in
                        ChangesFileSection(file: file)
                            .id("\(changes.revision)-\(file.path)")
                    }
                }
                if payload.truncated {
                    Text(String(localized: "变更过多，仅显示前面这些文件。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                if payload.outsideIncomplete == true || payload.outsideWindowed == true {
                    outsideNote(payload)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
            .padding(.bottom, 24)
        }
    }

    /// M4b part 1's flags: "may", never "are" — neither proves a file is
    /// missing. The windowed one stays quiet (caption, tertiary) so a long
    /// session does not carry a warning. Shown under the list and under the
    /// empty page alike: an empty git diff whose outside-repo part could not
    /// be read is exactly when the hint matters.
    @ViewBuilder private func outsideNote(_ payload: V2SessionChanges) -> some View {
        if payload.outsideIncomplete == true {
            Text(String(localized: "部分仓库外的改动可能未列出。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if payload.outsideWindowed == true {
            Text(String(localized: "更早的仓库外改动可能未列出。"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }


    private func emptyState(icon: String, title: String, message: String) -> some View {
        emptyState(icon: icon, title: title, message: message) { EmptyView() }
    }

    private func emptyState<Footnote: View>(
        icon: String,
        title: String,
        message: String,
        @ViewBuilder footnote: () -> Footnote
    ) -> some View {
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
            footnote()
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
                Task { await changes.retry() }
            }
            .buttonStyle(.bordered)
            if changes.selection != nil {
                // A scope that cannot be read (a commit rebased away, a
                // pruned upstream) must never trap the reader in it.
                Button(String(localized: "回到全部变更")) {
                    Task { await changes.select(nil) }
                }
                .buttonStyle(.borderless)
            }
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
            Image(ChangeFileIcon.resolve(file.path).assetName)
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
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
                if let originNote {
                    Text(originNote)
                        .font(SettingsStyle.text(11))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        .lineLimit(1)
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

    /// Where a merged entry comes from (M4b part 1). An ignored file sits
    /// inside the repository, so it is never called "outside the repository".
    private var originNote: String? {
        if file.ignored == true { return String(localized: "被 .gitignore 忽略的文件") }
        if file.outsideRepo == true { return String(localized: "仓库外") }
        return nil
    }

    private var statusBadge: some View {
        Text(statusLabel)
            .font(SettingsStyle.text(10, weight: .semibold))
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
        default: SettingsStyle.secondary(colorScheme)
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

// MARK: - Commit list

/// Official `DiffCommitList`: the branch's commits, newest first; choosing
/// one reloads the sheet with that commit's own diff (first parent).
/// Visual inferred (standard `List`), no official frame yet.
private struct DiffCommitList: View {
    let scopes: V2SessionChangeScopes
    let selected: String?
    let choose: (V2SessionChangeScopes.Commit) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if scopes.commits.isEmpty {
                    Text(String(localized: "这个分支没有可选的提交。"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(scopes.commits) { commit in
                                Button { choose(commit) } label: { row(commit) }
                                    .buttonStyle(.plain)
                            }
                        } footer: {
                            if scopes.commitsTruncated {
                                Text(String(localized: "仅列出最近 \(scopes.commits.count) 个提交。"))
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(String(localized: "选择提交"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        AppSymbol("xmark", size: 20).foregroundStyle(.primary)
                    }
                    .accessibilityLabel(String(localized: "关闭"))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
    }

    private func row(_ commit: V2SessionChangeScopes.Commit) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: commit.shortSha)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: commit.subject)
                    .font(.system(size: 15))
                    .lineLimit(2)
                if let time = Self.relative(commit.authorTime) {
                    Text(verbatim: time)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
            if commit.sha == selected {
                AppSymbol("checkmark", size: 13).foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }

    private static let isoParser = ISO8601DateFormatter()

    static func relative(_ iso: String?) -> String? {
        guard let iso, let date = isoParser.date(from: iso) else { return nil }
        return date.formatted(.relative(presentation: .named))
    }
}
