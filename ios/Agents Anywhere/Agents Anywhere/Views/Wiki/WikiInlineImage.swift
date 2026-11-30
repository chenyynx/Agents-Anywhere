import SwiftUI
import Textual
import UIKit

// MARK: - Loader

/// Turns the two image forms a Wiki note can contain into one attachment:
///
/// - `![[附件/x.jpg]]` / `![alt](aa-wiki-image://open?path=…&name=…)` — the
///   embed rewritten by `WikiLinkParser`; the URL carries a vault path.
/// - `![](图.jpg)` — a plain relative image; it is resolved from the note's
///   folder (or by unique file name) when the attachment loads.
///
/// Remote http(s) images keep working through `AsyncImage`; everything else is
/// rejected so Textual leaves the original alt text alone.
nonisolated struct WikiInlineImageLoader: AttachmentLoader {
    /// Vault folder of the note being rendered, e.g. `日记` for `日记/今天.md`.
    /// Used only for plain relative Markdown images.
    var noteFolder: String = ""

    func attachment(
        for url: URL,
        text: String,
        environment: ColorEnvironmentValues
    ) async throws -> WikiInlineImageAttachment {
        let source: WikiInlineImageSource
        if let path = WikiLinkParser.imagePath(from: url) {
            guard Self.isSafeVaultPath(path) else { throw WikiInlineImageError.unsupportedURL }
            let name = Self.queryName(in: url) ?? (path as NSString).lastPathComponent
            source = .vault(path: path, name: name)
        } else if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            source = .remote(url)
        } else {
            // A plain relative image (`![](图.jpg)`) has no scheme; a custom
            // `baseURL` on StructuredText turns it into an absolute URL with a
            // made-up scheme. Both reduce to a vault-relative path; anything
            // without a path (data:, mailto:, …) is left to Textual as alt text.
            var path = url.path
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasPrefix("/") { path.removeFirst() }
            guard !path.isEmpty, Self.isSafeVaultPath(path) else {
                throw WikiInlineImageError.unsupportedURL
            }
            source = .vault(path: path, name: (path as NSString).lastPathComponent)
        }
        return WikiInlineImageAttachment(source: source, alt: text, noteFolder: noteFolder)
    }

    /// A note can contain `![[../../secret.jpg]]`; the connector's download
    /// path is not a root jail, so an image embed must never walk out of the
    /// vault just by opening a note.
    private static func isSafeVaultPath(_ path: String) -> Bool {
        let segments = path
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains(where: { $0 == ".." })
    }

    private static func queryName(in url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let name = components.queryItems?.first(where: { $0.name == "name" })?.value,
              !name.isEmpty
        else { return nil }
        return name
    }
}

// MARK: - Attachment

nonisolated enum WikiInlineImageSource: Hashable, Sendable {
    /// A vault-relative path plus the file's display name. The name doubles as
    /// a unique-filename fallback when the declared path no longer exists.
    case vault(path: String, name: String)
    case remote(URL)

    var displayName: String {
        switch self {
        case let .vault(path, name):
            return name.isEmpty ? (path as NSString).lastPathComponent : name
        case let .remote(url):
            let last = url.lastPathComponent
            return last.isEmpty ? url.absoluteString : last
        }
    }
}

nonisolated enum WikiInlineImageError: Error, Equatable {
    case unsupportedURL
    case decodeFailed
}

nonisolated struct WikiInlineImageAttachment: Attachment {
    let source: WikiInlineImageSource
    let alt: String
    let noteFolder: String

    var description: String {
        alt.isEmpty ? source.displayName : alt
    }

    @MainActor var body: some View {
        WikiInlineImageView(source: source, alt: alt, noteFolder: noteFolder)
            .textual.textSelectionExcluded()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, in environment: TextEnvironmentValues) -> CGSize {
        // The image's real aspect ratio is unknown until the download lands,
        // and Textual asks for a size synchronously. 4:3 matches the chat
        // Markdown image and leaves room for the loading/failure chip.
        let width = min(proposal.width ?? 320, 520)
        return CGSize(width: width, height: (width * 0.75).rounded())
    }
}

// MARK: - Load gate

/// Textual builds an attachment view for every image in the document, not
/// just the visible ones. Without a gate a note with dozens of images starts
/// dozens of HTTP downloads at once; cap the in-flight count.
actor WikiInlineImageLoadGate {
    static let shared = WikiInlineImageLoadGate(limit: 4)

    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init(limit: Int) {
        self.limit = limit
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Memory cache

/// Decoded images survive one note page (and one scroll) without a second
/// download. Keyed by vault id + path; `NSCache` drops entries under pressure.
nonisolated final class WikiInlineImageCache: @unchecked Sendable {
    static let shared = WikiInlineImageCache()

    /// Textual builds every attachment view for the whole document, not just
    /// the viewport. The cache must be bounded by bytes, not just count.
    private static let totalCostLimit = 64 * 1024 * 1024

    private let images = NSCache<NSString, UIImage>()

    private init() {
        images.countLimit = 64
        images.totalCostLimit = Self.totalCostLimit
    }

    func image(for key: String) -> UIImage? {
        images.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, for key: String) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        images.setObject(image, forKey: key as NSString, cost: Int(pixels * 4))
    }
}

// MARK: - View

struct WikiInlineImageView: View {
    let source: WikiInlineImageSource
    let alt: String
    let noteFolder: String

    @Environment(WikiModel.self) private var model: WikiModel?
    @Environment(\.colorScheme) private var scheme

    @State private var image: UIImage?
    /// Holds the downloaded temp file alive: `UIImage(contentsOfFile:)` keeps
    /// reading from disk, and `WorkspaceDownloadedFile` deletes its folder on
    /// deinit.
    @State private var retainedFile: WorkspaceDownloadedFile?
    @State private var resolvedPath: String?
    @State private var resolvedName: String?
    @State private var failed = false
    @State private var showsPreview = false
    @State private var attempt = 0

    private struct LoadRequest: Equatable {
        let source: WikiInlineImageSource
        let attempt: Int
    }

    var body: some View {
        switch source {
        case .vault:
            Button(action: tapped) {
                vaultContent
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showsPreview) { previewSheet }
            .task(id: LoadRequest(source: source, attempt: attempt)) {
                if let model {
                    await load(model: model)
                } else {
                    failed = true
                }
            }
        case let .remote(url):
            AsyncImage(url: url) { phase in
                switch phase {
                case let .success(remoteImage):
                    remoteImage
                        .resizable()
                        .scaledToFit()
                case .failure:
                    chip(source.displayName, symbol: "photo")
                case .empty:
                    ProgressView()
                @unknown default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(backgroundShape)
        }
    }

    private var vaultContent: some View {
        ZStack {
            backgroundShape
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else if failed {
                chip(resolvedName ?? source.displayName, symbol: "photo")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .accessibilityLabel(alt.isEmpty ? source.displayName : alt)
    }

    private var backgroundShape: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(WikiStyle.chip(scheme).opacity(0.45))
    }

    private func chip(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12))
            Text(title)
                .font(WikiStyle.font(12))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(WikiStyle.secondary(scheme))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            Capsule().fill(WikiStyle.chip(scheme).opacity(0.75))
        }
        .padding(10)
    }

    @ViewBuilder private var previewSheet: some View {
        if let model, let path = resolvedPath {
            WikiFilePreviewSheet(
                model: model,
                path: path,
                name: resolvedName ?? (path as NSString).lastPathComponent
            )
        }
    }

    private func tapped() {
        if failed {
            attempt += 1
        } else if model != nil, image != nil, resolvedPath != nil {
            showsPreview = true
        }
    }

    // MARK: Loading

    private func load(model: WikiModel) async {
        image = nil
        retainedFile = nil
        resolvedPath = nil
        resolvedName = nil
        failed = false

        let candidates = candidatePaths(model: model)
        guard !candidates.isEmpty else {
            failed = true
            return
        }

        for candidate in candidates {
            if let cached = WikiInlineImageCache.shared.image(for: cacheKey(model, candidate)) {
                image = cached
                resolvedPath = candidate
                resolvedName = (candidate as NSString).lastPathComponent
                return
            }
        }

        for candidate in candidates {
            await WikiInlineImageLoadGate.shared.acquire()
            do {
                try Task.checkCancellation()
                let file = try await model.download(path: candidate)
                try Task.checkCancellation()
                // Textual instantiates every attachment in the document, so a
                // 12 MP photo must not arrive as a 48 MB full-resolution bitmap.
                // Downsample to the reading column's pixel budget off the main
                // actor; the full-resolution preview downloads separately.
                let thumbnail = await Task.detached(priority: .userInitiated) {
                    ChatImageThumbnail.make(url: file.url, maxPixelSize: 1600)
                }.value
                try Task.checkCancellation()
                guard let thumbnail, let decoded = UIImage(data: thumbnail) else {
                    throw WikiInlineImageError.decodeFailed
                }
                WikiInlineImageCache.shared.store(decoded, for: cacheKey(model, candidate))
                retainedFile = file
                image = decoded
                resolvedPath = candidate
                resolvedName = (candidate as NSString).lastPathComponent
                await WikiInlineImageLoadGate.shared.release()
                return
            } catch {
                await WikiInlineImageLoadGate.shared.release()
                // Wrong guess (usually a note-relative name that this note does
                // not own); try the next candidate, but stop on cancellation.
                if Task.isCancelled { return }
                continue
            }
        }
        failed = true
        ClientDiagnosticsLog.shared.record(
            kind: "wiki.image.failed",
            detail: ["path": source.displayName, "candidates": "\(candidates.count)"],
            dedupe: true
        )
    }

    /// Resolution order for an embed: the path the parser wrote → unique file
    /// name → note-folder-relative. A plain relative Markdown image tries the
    /// note folder first, then the vault-root path, then the unique name.
    private func candidatePaths(model: WikiModel) -> [String] {
        guard case let .vault(path, name) = source else { return [] }
        var paths: [String] = []
        func add(_ value: String?) {
            guard let value else { return }
            var candidate = value.replacingOccurrences(of: "\\", with: "/")
            while candidate.hasPrefix("./") { candidate.removeFirst(2) }
            while candidate.hasPrefix("/") { candidate.removeFirst() }
            guard !candidate.isEmpty, !paths.contains(candidate) else { return }
            paths.append(candidate)
        }

        // A plain relative image resolves against the note's folder first; an
        // embed rewritten by WikiLinkParser already carries that folder, so the
        // prefix check below avoids `日记/日记/x.jpg`.
        if !noteFolder.isEmpty, !path.contains("/") {
            add(noteFolder + "/" + path)
        }
        add(path)
        add(model.resolveAttachment(path)?.path)
        if !noteFolder.isEmpty {
            let prefix = noteFolder + "/"
            if !path.hasPrefix(prefix) {
                add(prefix + path)
            }
        }
        // The rewrite may have resolved `![[x.jpg]]` to a note-relative path
        // that does not exist; fall back to the vault-wide unique file name.
        if name != path {
            add(model.resolveAttachment(name)?.path)
        }
        return paths.filter { !$0.split(separator: "/").contains(where: { $0 == ".." }) }
    }

    /// Include the scanned file's size/mtime so a device-side replacement of
    /// the same path does not serve a stale bitmap from the in-memory cache.
    private func cacheKey(_ model: WikiModel, _ path: String) -> String {
        let vault = model.current?.id ?? "no-vault"
        guard let attachment = model.attachment(path: path) else {
            return vault + "|" + path
        }
        return vault + "|" + path + "|" + String(attachment.size)
            + "|" + String(Int(attachment.modified.timeIntervalSince1970))
    }
}
