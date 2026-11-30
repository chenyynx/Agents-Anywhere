import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiLinkParserTests {
    @Test func rewritesBareLinkAndRoundTripsTarget() throws {
        let output = WikiLinkParser.rewriteMarkdown("See [[Note A]].")
        #expect(output.contains("[Note A]("))
        #expect(output.contains("aa-wiki://"))

        let url = try #require(WikiLinkParser.linkURL(target: "Note A"))
        #expect(WikiLinkParser.target(from: url) == "Note A")
    }

    @Test func aliasBecomesTheLabelWhileTargetStaysTheLink() throws {
        let output = WikiLinkParser.rewriteMarkdown("[[Note A|别名]]")
        let url = try #require(WikiLinkParser.linkURL(target: "Note A"))
        #expect(output == "[别名](\(url.absoluteString))")
    }

    @Test func headingIsPreservedInTheLink() throws {
        let url = try #require(WikiLinkParser.linkURL(target: "Note A", heading: "第二节"))
        #expect(WikiLinkParser.target(from: url) == "Note A")
        #expect(url.absoluteString.contains("heading="))
    }

    @Test func fencedCodeIsLeftUntouched() {
        let text = "```\n[[A]]\n```\n"
        #expect(WikiLinkParser.rewriteMarkdown(text) == text)
        #expect(WikiLinkParser.targets(in: text).isEmpty)
    }

    @Test func inlineCodeIsLeftUntouched() {
        let text = "写法是 `[[A]]`，不要替换。"
        #expect(WikiLinkParser.rewriteMarkdown(text) == text)
        #expect(WikiLinkParser.targets(in: text).isEmpty)
    }

    @Test func combiningMarksBreakLinkAndCodeDelimiters() {
        // Swift compares grapheme clusters; the combining mark makes the
        // bracket/backtick part of a larger character, so neither is a link.
        #expect(WikiLinkParser.targets(in: "[[\u{0301}X]]").isEmpty)
        #expect(WikiLinkParser.targets(in: "`\u{0301}x` [[A]]").isEmpty)
    }

    @Test func targetsDedupeAndNormalize() {
        let refs = WikiLinkParser.targets(in: "[[A]] [[a.md]] [[Folder/B#标题|别名]]")
        #expect(refs.map(\.normalized) == ["a", "folder/b"])
        #expect(refs.first?.raw == "A")
    }

    @Test func normalizeStripsMarkdownExtensionAndBackslashes() {
        #expect(WikiLinkParser.normalizeTarget(" .\\Folder\\Note.MD ") == "folder/note")
    }

    @Test func strippingTitleDropsOnlyTheMatchingLeadingHeading() {
        let content = "# 项目 A\n\n正文"
        #expect(WikiLinkParser.strippingTitle(content, title: "项目 A") == "正文")
        #expect(WikiLinkParser.strippingTitle(content, title: "别的标题") == content)
    }

    @Test func fileNameSanitizesForbiddenCharacters() {
        #expect(WikiLinkParser.fileName(from: "a/b:c*d") == "a-b-c-d")
        #expect(WikiLinkParser.fileName(from: "   ") == String(localized: "Untitled"))
    }

    // MARK: Inline image embeds

    @Test func imageEmbedBecomesAnInlineImageURL() throws {
        let output = WikiLinkParser.rewriteMarkdown("![[附件/猫 图.jpg]]")
        #expect(output.hasPrefix("![猫 图.jpg]("))
        let url = try #require(imageURL(in: output))
        #expect(url.scheme == WikiLinkParser.imageScheme)
        #expect(WikiLinkParser.imagePath(from: url) == "附件/猫 图.jpg")
    }

    @Test func imageEmbedAliasBecomesAltTextAndNameStaysTheFileName() throws {
        let output = WikiLinkParser.rewriteMarkdown("![[附件/图.png|封面]]")
        #expect(output.hasPrefix("![封面]("))
        let url = try #require(imageURL(in: output))
        #expect(WikiLinkParser.imagePath(from: url) == "附件/图.png")
        #expect(queryValue("name", in: url) == "图.png")
    }

    @Test func bareImageEmbedResolvesAgainstTheNoteFolder() throws {
        let output = WikiLinkParser.rewriteMarkdown("![[x.jpg]]", notePath: "日记/今天.md")
        let url = try #require(imageURL(in: output))
        #expect(WikiLinkParser.imagePath(from: url) == "日记/x.jpg")
    }

    @Test func slashedImageEmbedStaysVaultRelative() throws {
        let output = WikiLinkParser.rewriteMarkdown("![[附件/x.jpg]]", notePath: "日记/今天.md")
        let url = try #require(imageURL(in: output))
        #expect(WikiLinkParser.imagePath(from: url) == "附件/x.jpg")
    }

    @Test func nonImageEmbedDegradesToAPlainWikilink() {
        let note = WikiLinkParser.rewriteMarkdown("![[笔记]]")
        #expect(note.hasPrefix("[笔记]("))
        #expect(!note.contains(WikiLinkParser.imageScheme))
        #expect(note.contains("aa-wiki://"))

        let pdf = WikiLinkParser.rewriteMarkdown("![[附件/说明书.pdf|说明书]]")
        #expect(pdf.hasPrefix("[说明书]("))
        #expect(!pdf.contains(WikiLinkParser.imageScheme))
    }

    @Test func imageEmbedInsideCodeIsNotRewritten() {
        let fenced = "```\n![[附件/x.jpg]]\n```"
        #expect(WikiLinkParser.rewriteMarkdown(fenced) == fenced)

        let inline = "写法 `![[附件/x.jpg]]` 不要替换"
        #expect(WikiLinkParser.rewriteMarkdown(inline) == inline)
    }

    @Test func plainRelativeImagesAreLeftForTheLoader() {
        let text = "![](附件/x.jpg)\n![图](图.png)"
        #expect(WikiLinkParser.rewriteMarkdown(text, notePath: "日记/今天.md") == text)
    }

    @Test func imageURLRoundTripsAndRejectsForeignSchemes() throws {
        let url = try #require(WikiLinkParser.imageURL(path: "附件/猫 图.jpg", name: "猫 图.jpg"))
        #expect(WikiLinkParser.imagePath(from: url) == "附件/猫 图.jpg")
        #expect(queryValue("name", in: url) == "猫 图.jpg")

        let bare = try #require(WikiLinkParser.imageURL(path: "x.jpg", name: nil))
        #expect(WikiLinkParser.imagePath(from: bare) == "x.jpg")
        #expect(queryValue("name", in: bare) == nil)

        let plainLink = try #require(WikiLinkParser.linkURL(target: "A"))
        #expect(WikiLinkParser.imagePath(from: plainLink) == nil)
    }

    @Test func imageEmbedAndPlainLinkCoexistOnOneLine() {
        let output = WikiLinkParser.rewriteMarkdown("看 [[A]] 和 ![[b.png|图]] 结束")
        #expect(output.contains("[A]("))
        #expect(output.contains("![图]("))
        #expect(!output.contains("[["))
    }

    @Test func embedRejectsParentTraversal() {
        let output = WikiLinkParser.rewriteMarkdown("![[../../secret.jpg]]")
        // It must not become an image URL; a plain wikilink is the safe
        // fallback (the path is still visible but never auto-downloaded).
        #expect(!output.contains(WikiLinkParser.imageScheme))
        #expect(output.contains(WikiLinkParser.scheme))
    }

    private func imageURL(in markdown: String) -> URL? {
        markdownDestination(of: markdown).flatMap { URL(string: $0) }
    }

    private func markdownDestination(of markdown: String) -> String? {
        guard let open = markdown.range(of: "](") else { return nil }
        let rest = markdown[open.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { return nil }
        return String(rest[..<close])
    }

    private func queryValue(_ name: String, in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == name })?
            .value
    }
}

@Suite @MainActor struct WikiVaultRegistryTests {
    private func defaults() -> (UserDefaults, String) {
        let name = "aa-wiki-tests-" + UUID().uuidString
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func startsEmptyAndRoundTrips() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }

        let registry = WikiVaultRegistry(defaults: store)
        #expect(registry.load().isEmpty)

        let vault = WikiVault(
            id: "v1",
            name: "My Wiki",
            connectorId: "c1",
            root: "~/AgentsAnywhere/wiki",
            template: WikiTemplate.notes.rawValue,
            createdAt: Date(timeIntervalSince1970: 0)
        )
        registry.save([vault])
        #expect(registry.load() == [vault])
    }
}
