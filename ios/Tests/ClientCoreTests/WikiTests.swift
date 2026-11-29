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
