import SwiftUI

/// The vault home: one folder card per top-level domain, then the notes that
/// live at the vault root ("散页"). Nothing below this level is a card — the
/// domain page is a flat tree on one sheet.
struct WikiHomeScreen: View {
    let model: WikiModel
    @Binding var path: [WikiRoute]
    var onCompose: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var query = ""

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if model.isLoading && model.notes.isEmpty {
                    loadingState
                } else if let message = model.scanErrorMessage, model.notes.isEmpty {
                    errorState(message)
                } else if model.hasLoadedOnce && model.notes.isEmpty {
                    emptyState
                } else if searching {
                    searchSheet
                } else {
                    indexContent
                }
            }
            .padding(.horizontal, WikiStyle.inset)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .background(WikiStyle.background(scheme).ignoresSafeArea())
        .refreshable { await model.refresh() }
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: String(localized: "搜索笔记")
        )
    }

    // MARK: - Index

    private var indexContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            WikiSyncStatusLine(model: model)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 24),
                    GridItem(.flexible(), spacing: 24)
                ],
                alignment: .leading,
                spacing: 14
            ) {
                ForEach(model.domainNodes) { node in
                    WikiDomainCard(node: node, scheme: scheme) {
                        path.append(.domain(node.path))
                    }
                }
            }

            if !model.looseNotes.isEmpty {
                WikiLooseNotesCard(notes: model.looseNotes, scheme: scheme) { note in
                    path.append(.note(note.path))
                }
            }
        }
        // Match the column gap to the outer gutters: the old 28/12 pair read
        // as a narrow middle between wide sides.
        .padding(.horizontal, 8)
    }

    // MARK: - Search

    private var searchResults: [WikiNoteSummary] {
        model.sortOrder.notes(model.search(query))
    }

    private var searchSheet: some View {
        let results = searchResults
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("搜索结果")
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text("\(results.count)")
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
            }
            .padding(.bottom, 6)

            if results.isEmpty {
                Text("没找到匹配的笔记")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .padding(.vertical, 20)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, note in
                        Button {
                            path.append(.note(note.path))
                        } label: {
                            searchRow(note)
                        }
                        .buttonStyle(WikiPressStyle())
                        if index < results.count - 1 {
                            Rectangle()
                                .fill(WikiStyle.hairline(scheme))
                                .frame(height: 0.5)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background { WikiPaperCard(scheme: scheme, ruled: false, grain: false) }
    }

    private func searchRow(_ note: WikiNoteSummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title)
                    .font(WikiStyle.font(16))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Text(note.folder.isEmpty ? "根目录" : note.folder)
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(note.modified.formatted(.relative(presentation: .named)))
                .font(WikiStyle.font(11.5))
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
            AppSymbol("anthropicon.caretRight", size: 11)
                .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.45))
        }
        .frame(minHeight: 52)
        .contentShape(.rect)
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(WikiStyle.accent)
            Text("正在读取…")
                .font(WikiStyle.font(13))
                .foregroundStyle(WikiStyle.secondary(scheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("没能读取这个库")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text(message)
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button("重试") {
                Task { await model.refresh() }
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

    private var emptyState: some View {
        VStack(spacing: 16) {
            WikiBlankSheetMark(scheme: scheme)
            VStack(spacing: 6) {
                Text("这个库还是空的")
                    .font(WikiStyle.font(17, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                Text("新建一篇笔记，或让 Agent 写一篇。")
                    .font(WikiStyle.font(13))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .multilineTextAlignment(.center)
            }
            Button {
                onCompose("")
            } label: {
                Text("新建笔记")
                    .font(WikiStyle.font(14, weight: .medium))
                    .foregroundStyle(WikiStyle.prominentLabel(scheme))
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
            }
            .buttonStyle(WikiPressStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }
}

// MARK: - Domain card

/// One top-level folder as a rounded square on the desk's paper surface. The
/// outer silhouette stays square; the folder identity is the official folder
/// glyph, the warm paper tone and the count, not an external tab.
/// A white paper card with a thin sheet stacked behind it: the domain cards
/// need the physical paper feel the flat white fill lost, without returning
/// to the beige folder colour.
struct WikiCardPaper: View {
    let scheme: ColorScheme
    var seed: UInt64 = 3

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .fill(WikiStyle.chip(scheme))
                .overlay {
                    RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                        .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 0.75)
                }
                .offset(y: 4)
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.35 : 0.06),
                    radius: 3,
                    x: 0,
                    y: 2
                )

            WikiFolderSurface(
                shape: RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous),
                scheme: scheme,
                elevation: .rest,
                bodyTop: nil,
                seed: seed,
                whitePaper: true
            )
        }
    }
}

struct WikiDomainCard: View {
    let node: WikiTreeNode
    let scheme: ColorScheme
    let action: () -> Void

    private var previews: [String] {
        if !node.notes.isEmpty {
            return node.notes.prefix(2).map(\.title)
        }
        return node.children.prefix(2).map(\.name)
    }

    private var meta: String {
        guard node.noteCount > 0 else { return "空" }
        var parts: [String] = []
        if node.folderCount > 0 {
            parts.append("\(node.folderCount) 个文件夹")
        }
        parts.append(node.latestModified.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        HStack(spacing: 4) {
                            AppSymbol("anthropicon.folder", size: 11)
                            Text("\(node.noteCount) 篇")
                                .font(WikiStyle.font(11, weight: .medium))
                        }
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(WikiStyle.chip(scheme).opacity(0.55)))
                        .overlay {
                            Capsule()
                                .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1)
                        }
                        .accessibilityHidden(true)

                        Spacer(minLength: 0)
                    }

                    Spacer(minLength: 6)

                    if !previews.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(previews.indices, id: \.self) { index in
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(WikiStyle.secondary(scheme).opacity(0.35))
                                        .frame(width: 2.5, height: 2.5)
                                    Text(previews[index])
                                        .font(WikiStyle.font(10.5))
                                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.78))
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    Text(node.name)
                        .font(WikiStyle.font(16, weight: .medium))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(meta)
                        .font(WikiStyle.font(10.5))
                        .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                .padding(14)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            .aspectRatio(1, contentMode: .fit)
            .background { WikiCardPaper(scheme: scheme, seed: 3) }
            .overlay {
                RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                    .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(WikiFolderPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            Text(node.noteCount == 0 ? "\(node.name)，空" : "\(node.name)，\(node.noteCount) 篇")
        )
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Loose notes

/// Root-level notes are loose sheets, not folders: a wide paper card with one
/// compact row per note. They sit at the same level as the domain cards.
struct WikiLooseNotesCard: View {
    let notes: [WikiNoteSummary]
    let scheme: ColorScheme
    let onOpen: (WikiNoteSummary) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                AppSymbol("anthropicon.file", size: 13)
                    .foregroundStyle(WikiStyle.text300(scheme).opacity(0.8))
                Text("散页")
                    .font(WikiStyle.font(13, weight: .medium))
                    .foregroundStyle(WikiStyle.header(scheme))
                Spacer(minLength: 8)
                Text("\(notes.count)")
                    .font(WikiStyle.font(10.5, weight: .medium))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.7))
            }
            .padding(.bottom, 10)

            ForEach(Array(notes.enumerated()), id: \.element.id) { index, note in
                Button {
                    onOpen(note)
                } label: {
                    row(note)
                }
                .buttonStyle(WikiPressStyle())
                if index < notes.count - 1 {
                    Rectangle()
                        .fill(WikiStyle.hairline(scheme))
                        .frame(height: 0.5)
                }
            }
        }
        .padding(16)
        .background { WikiCardPaper(scheme: scheme, seed: 5) }
        .overlay {
            RoundedRectangle(cornerRadius: WikiStyle.cardRadius, style: .continuous)
                .strokeBorder(WikiStyle.cardBorder(scheme), lineWidth: 1)
        }
    }

    private func row(_ note: WikiNoteSummary) -> some View {
        HStack(spacing: 10) {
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
}

// MARK: - Sync status

struct WikiSyncStatusLine: View {
    let model: WikiModel

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Text("\(model.notes.count) 篇")
                .font(WikiStyle.mono(10.5))
            Circle()
                .fill(WikiStyle.secondary(scheme).opacity(0.4))
                .frame(width: 3, height: 3)
            Text("\(model.folderTotal) 个文件夹")
                .font(WikiStyle.mono(10.5))

            Spacer(minLength: 8)

            if model.scanErrorMessage != nil {
                HStack(spacing: 4) {
                    Circle()
                        .fill(WikiStyle.amber(scheme))
                        .frame(width: 5, height: 5)
                    Text("同步没完成")
                    Button("重试") {
                        Task { await model.refresh() }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WikiStyle.blue(scheme))
                }
                .foregroundStyle(WikiStyle.amber(scheme))
            } else if model.hasLoadedOnce {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                    Text("已同步")
                }
                .foregroundStyle(WikiStyle.green(scheme))
            }
        }
        .font(WikiStyle.font(10.5, weight: .medium))
        .foregroundStyle(WikiStyle.secondary(scheme))
    }
}

// MARK: - Blank sheet mark

/// 一张带折角的空白纸：空态/错误态的小插画，替代彩色图标块。
struct WikiBlankSheetMark: View {
    let scheme: ColorScheme

    var body: some View {
        let shape = WikiSheetShape(fold: 18, corner: 14)
        ZStack(alignment: .topLeading) {
            shape
                .fill(WikiStyle.card(scheme))
                .shadow(
                    color: .black.opacity(scheme == .dark ? 0.30 : 0.06),
                    radius: 8,
                    x: 0,
                    y: 4
                )
            shape.strokeBorder(
                WikiStyle.cardBorder(scheme),
                lineWidth: 1 / UIScreen.main.scale
            )
            VStack(alignment: .leading, spacing: 7) {
                Capsule()
                    .fill(WikiStyle.inkLine(scheme))
                    .frame(width: 44, height: 3)
                Capsule()
                    .fill(WikiStyle.inkLine(scheme).opacity(0.55))
                    .frame(width: 56, height: 2)
                Capsule()
                    .fill(WikiStyle.accent.opacity(0.85))
                    .frame(width: 34, height: 2.5)
            }
            .padding(14)
        }
        .frame(width: 92, height: 116)
        .overlay(alignment: .topTrailing) {
            WikiFoldFlap(scheme: scheme, size: 18, edge: WikiStyle.hairline(scheme))
        }
        .accessibilityHidden(true)
    }
}
