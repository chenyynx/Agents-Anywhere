import Foundation

// MARK: - Vault

/// One Wiki vault: a markdown folder owned by a connector host.
///
/// The vault registry lives on the phone for M1; the server-side registry lands
/// with the realtime milestone. `root` is an absolute path on the connector.
nonisolated struct WikiVault: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var name: String
    var connectorId: String
    var root: String
    var template: String
    var createdAt: Date
    /// Last scan's counts, kept on the phone so the vault menu can show them
    /// without walking every vault. Missing for vaults not scanned yet.
    var noteCount: Int? = nil
    var folderCount: Int? = nil

    var path: String { root }
}

// MARK: - Notes

nonisolated struct WikiNoteSummary: Identifiable, Equatable, Sendable, Hashable {
    let path: String
    let title: String
    let modified: Date
    let size: Int

    var id: String { path }

    /// Folder shown in the list; empty for a note at the vault root.
    var folder: String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/")
    }
}

nonisolated struct WikiNote: Equatable, Sendable {
    let path: String
    let title: String
    let content: String
    /// sha256 from the read; the next write uses it as `ifMatch`.
    let sha256: String
    let modified: Date
    /// True when the body came from the offline mirror. The reader shows it
    /// read-only: writes still need the connector.
    var isCached: Bool = false

    var folder: String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/")
    }
}

// MARK: - Link parser

nonisolated struct WikiLinkRef: Equatable, Sendable, Hashable {
    /// Target exactly as written inside `[[...]]` (without heading/alias).
    let raw: String
    /// Lowercased, `.md`-stripped, slash-normalized form used for backlinks.
    let normalized: String
}

/// Parses and rewrites `[[wikilinks]]` for rendering and indexing.
///
/// Fenced code blocks and inline code spans are left untouched, so a note can
/// document the syntax without linking itself. The rewrite turns a link into a
/// normal markdown link with the `aa-wiki` scheme; the view intercepts that
/// scheme through SwiftUI's `openURL` environment.
nonisolated enum WikiLinkParser {
    static let scheme = "aa-wiki"

    /// Scheme for inline image embeds. `![[附件/x.jpg]]` is rewritten to
    /// `![x.jpg](aa-wiki-image://open?path=…&name=…)`; `WikiInlineImageLoader`
    /// (app target) turns that URL back into a vault path.
    static let imageScheme = "aa-wiki-image"

    // MARK: Targets

    static func targets(in text: String) -> [WikiLinkRef] {
        var refs: [WikiLinkRef] = []
        var seen = Set<String>()
        forEachLink(in: text) { link in
            let normalized = normalizeTarget(link.target)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { return }
            refs.append(WikiLinkRef(raw: link.target, normalized: normalized))
        }
        return refs
    }

    static func normalizeTarget(_ target: String) -> String {
        var value = target.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.replacingOccurrences(of: "\\", with: "/")
        while value.hasPrefix("./") { value.removeFirst(2) }
        if value.lowercased().hasSuffix(".md") { value.removeLast(3) }
        return value.lowercased()
    }

    // MARK: Rewrite

    /// Rewrites wikilinks and Obsidian image embeds for display.
    ///
    /// `notePath` is the vault-relative path of the note being rendered. It
    /// resolves bare embed names (`![[x.jpg]]`) against the note's folder;
    /// callers that only need link rewriting can omit it (old call sites).
    static func rewriteMarkdown(_ text: String, notePath: String? = nil) -> String {
        var output: [String] = []
        var fence: String?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker) { fence = nil }
                output.append(line)
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                output.append(line)
                continue
            }
            output.append(rewriteInline(line, notePath: notePath))
        }
        return output.joined(separator: "\n")
    }

    private static func rewriteInline(_ line: String, notePath: String?) -> String {
        let characters = Array(line)
        var output = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]

            if character == "`" {
                var run = 1
                while index + run < characters.count, characters[index + run] == "`" { run += 1 }
                let marker = String(repeating: "`", count: run)
                var cursor = index + run
                var closed = false
                while cursor < characters.count {
                    if characters[cursor] == "`" {
                        var closingRun = 1
                        while cursor + closingRun < characters.count, characters[cursor + closingRun] == "`" {
                            closingRun += 1
                        }
                        if closingRun == run {
                            let end = cursor + closingRun
                            output += String(characters[index..<end])
                            index = end
                            closed = true
                            break
                        }
                        cursor += closingRun
                    } else {
                        cursor += 1
                    }
                }
                if !closed {
                    output += marker
                    index += run
                }
                continue
            }

            if character == "!", index + 2 < characters.count,
               characters[index + 1] == "[", characters[index + 2] == "[" {
                if let close = closingBrackets(characters, from: index + 3) {
                    let inner = String(characters[(index + 3)..<close])
                    if let embed = parse(inner), !embed.target.isEmpty {
                        output += embedMarkdown(embed, notePath: notePath)
                        index = close + 2
                        continue
                    }
                }
            }

            if character == "[", index + 1 < characters.count, characters[index + 1] == "[" {
                if let close = closingBrackets(characters, from: index + 2) {
                    let inner = String(characters[(index + 2)..<close])
                    if let link = parse(inner), !link.target.isEmpty {
                        output += markdownLink(link)
                        index = close + 2
                        continue
                    }
                }
            }

            output.append(character)
            index += 1
        }
        return output
    }

    private static func closingBrackets(_ characters: [Character], from start: Int) -> Int? {
        guard start + 1 < characters.count else { return nil }
        var index = start
        while index + 1 < characters.count {
            if characters[index] == "]", characters[index + 1] == "]" { return index }
            index += 1
        }
        return nil
    }

    // MARK: Parse / build

    private struct ParsedLink {
        let target: String
        let heading: String?
        let alias: String?
    }

    private static func parse(_ inner: String) -> ParsedLink? {
        let parts = inner.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let head = String(parts[0])
        let alias = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let headParts = head.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let target = String(headParts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = headParts.count > 1
            ? String(headParts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        guard !target.isEmpty else { return nil }
        return ParsedLink(
            target: target,
            heading: heading?.isEmpty == true ? nil : heading,
            alias: alias?.isEmpty == true ? nil : alias
        )
    }

    private static func markdownLink(_ link: ParsedLink) -> String {
        guard let url = linkURL(target: link.target, heading: link.heading) else { return "[[" + link.target + "]]" }
        let label = escapeLabel(link.alias ?? link.target)
        return "[\(label)](\(url.absoluteString))"
    }

    /// `![[...]]` is an Obsidian embed. Image extensions become an inline
    /// image pointing at `aa-wiki-image://`; everything else (a note or a
    /// non-image attachment such as PDF) degrades to the ordinary wikilink and
    /// drops the `!`. M1.5 has no note-embed renderer, and rendering a PDF as
    /// an image would fail; the file stays reachable from the attachment list
    /// and from `[[附件/x.pdf|名]]`.
    private static func embedMarkdown(_ embed: ParsedLink, notePath: String?) -> String {
        guard WikiFileKind(name: embed.target).isImage else { return markdownLink(embed) }
        guard let path = resolveEmbedPath(embed.target, notePath: notePath) else {
            return markdownLink(embed)
        }
        let name = (path as NSString).lastPathComponent
        guard let url = imageURL(path: path, name: name) else { return markdownLink(embed) }
        let label = escapeLabel(embed.alias ?? name)
        return "![\(label)](\(url.absoluteString))"
    }

    /// Bare embed names resolve against the note's folder, so `![[x.jpg]]` in
    /// `日记/今天.md` points at `日记/x.jpg`. Names containing a slash are
    /// vault-relative and stay as written (the picker uploads to `附件/…`).
    private static func resolveEmbedPath(_ target: String, notePath: String?) -> String? {
        var path = target.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }
        guard !path.isEmpty,
              !path.split(separator: "/").contains(where: { $0 == ".." })
        else { return nil }
        guard !path.contains("/"), let notePath else { return path }
        let parts = notePath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return path }
        return parts.dropLast().joined(separator: "/") + "/" + path
    }

    // MARK: Inline images

    /// Builds the URL behind a rewritten `![[...]]` image. `name` is the
    /// file's display name; the loader shows it when the download fails, and
    /// uses it as a unique-filename fallback when `path` is stale.
    static func imageURL(path: String, name: String?) -> URL? {
        var components = URLComponents()
        components.scheme = imageScheme
        components.host = "open"
        var items = [URLQueryItem(name: "path", value: path)]
        if let name, !name.isEmpty {
            items.append(URLQueryItem(name: "name", value: name))
        }
        components.queryItems = items
        return components.url
    }

    static func imagePath(from url: URL) -> String? {
        guard url.scheme == imageScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !path.isEmpty
        else { return nil }
        return path
    }

    private static func escapeLabel(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    static func linkURL(target: String, heading: String? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        var items = [URLQueryItem(name: "target", value: target)]
        if let heading, !heading.isEmpty {
            items.append(URLQueryItem(name: "heading", value: heading))
        }
        components.queryItems = items
        return components.url
    }

    static func target(from url: URL) -> String? {
        guard url.scheme == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let target = components.queryItems?.first(where: { $0.name == "target" })?.value,
              !target.isEmpty
        else { return nil }
        return target
    }

    // MARK: Rendering helpers

    /// Drops a leading `# Title` when it repeats the note's own title, so the
    /// page does not show the same heading twice.
    static func strippingTitle(_ content: String, title: String) -> String {
        var lines = content.components(separatedBy: "\n")
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              lines[first].trimmingCharacters(in: .whitespaces).hasPrefix("# ")
        else { return content }
        let heading = String(
            lines[first].trimmingCharacters(in: .whitespaces).dropFirst(2)
        ).trimmingCharacters(in: .whitespaces)
        guard heading.caseInsensitiveCompare(title) == .orderedSame else { return content }
        lines.remove(at: first)
        if lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        return lines.joined(separator: "\n")
    }

    /// A filesystem-safe note name; empty titles fall back to "Untitled".
    static func fileName(from title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.components(separatedBy: forbidden).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.isEmpty { name = String(localized: "Untitled") }
        return String(name.prefix(120))
    }

    private static func forEachLink(in text: String, _ body: (ParsedLink) -> Void) {
        var fence: String?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                continue
            }
            let characters = Array(line)
            var index = 0
            while index < characters.count {
                if characters[index] == "`" {
                    var run = 1
                    while index + run < characters.count, characters[index + run] == "`" { run += 1 }
                    var cursor = index + run
                    while cursor < characters.count {
                        if characters[cursor] == "`" {
                            var closingRun = 1
                            while cursor + closingRun < characters.count, characters[cursor + closingRun] == "`" {
                                closingRun += 1
                            }
                            if closingRun == run { cursor += closingRun; break }
                            cursor += closingRun
                        } else {
                            cursor += 1
                        }
                    }
                    index = max(cursor, index + run)
                    continue
                }
                if characters[index] == "[", index + 1 < characters.count, characters[index + 1] == "[" {
                    if let close = closingBrackets(characters, from: index + 2) {
                        if let link = parse(String(characters[(index + 2)..<close])) {
                            body(link)
                        }
                        index = close + 2
                        continue
                    }
                }
                index += 1
            }
        }
    }
}

// MARK: - Vault registry

/// Phone-side vault registry for M1. The server registry (shared across
/// devices) replaces this in the realtime milestone; the on-disk shape stays
/// compatible so migrating is a copy.
nonisolated struct WikiVaultRegistry {
    static let storageKey = "aa.wiki.vaults.v1"
    static let lastVaultKey = "aa.wiki.lastVaultID"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [WikiVault] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let vaults = try? JSONDecoder().decode([WikiVault].self, from: data)
        else { return [] }
        return vaults
    }

    func save(_ vaults: [WikiVault]) {
        guard let data = try? JSONEncoder().encode(vaults) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    func lastVaultID() -> String? {
        defaults.string(forKey: Self.lastVaultKey)
    }

    func saveLastVaultID(_ id: String) {
        defaults.set(id, forKey: Self.lastVaultKey)
    }

    /// Called when the last vault leaves the registry; the empty string is a
    /// valid "no vault" marker, but a missing key reads more honestly.
    func clearLastVaultID() {
        defaults.removeObject(forKey: Self.lastVaultKey)
    }
}
