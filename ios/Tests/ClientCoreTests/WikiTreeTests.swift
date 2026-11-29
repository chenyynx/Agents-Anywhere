import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiTreeTests {
    private func note(_ path: String, modified: TimeInterval = 0) -> WikiNoteSummary {
        let name = (path as NSString).lastPathComponent
        return WikiNoteSummary(
            path: path,
            title: (name as NSString).deletingPathExtension,
            modified: Date(timeIntervalSince1970: modified),
            size: 0
        )
    }

    @Test func buildsFoldersAndCountsTheSubtree() throws {
        let notes = [
            note("A/one.md"),
            note("A/B/two.md"),
            note("A/B/C/three.md"),
            note("D/four.md")
        ]

        let nodes = WikiTree.nodes(notes: notes, sort: .nameAscending)
        #expect(nodes.map(\.name) == ["A", "D"])

        let a = try #require(nodes.first)
        #expect(a.noteCount == 3)
        #expect(a.folderCount == 2)
        #expect(a.notes.map(\.title) == ["one"])

        let b = try #require(a.children.first)
        #expect(b.path == "A/B")
        #expect(b.noteCount == 2)
        #expect(b.notes.map(\.title) == ["two"])

        let c = try #require(b.children.first)
        #expect(c.noteCount == 1)
        #expect(c.folderCount == 0)
    }

    @Test func sortsFoldersAndNotesIndependently() {
        let notes = [
            note("B/z.md", modified: 1),
            note("A/a.md", modified: 2),
            note("A/b.md", modified: 3)
        ]

        let byName = WikiTree.nodes(notes: notes, sort: .nameAscending)
        #expect(byName.map(\.name) == ["A", "B"])
        #expect(byName[0].notes.map(\.title) == ["a", "b"])

        let byModified = WikiTree.nodes(notes: notes, sort: .modifiedNewest)
        #expect(byModified.map(\.name) == ["A", "B"])
        #expect(byModified[0].notes.map(\.title) == ["b", "a"])
    }

    @Test func scopesToTheRequestedBaseFolder() {
        let notes = [
            note("A/B/one.md"),
            note("A/two.md"),
            note("C/three.md")
        ]

        let nodes = WikiTree.nodes(notes: notes, base: "A", sort: .nameAscending)
        #expect(nodes.map(\.name) == ["B"])
        #expect(nodes[0].noteCount == 1)
    }

    @Test func emptyInputProducesNoNodes() {
        #expect(WikiTree.nodes(notes: [], sort: .nameAscending).isEmpty)
    }

    @Test func directoryParameterDefaultsToNotesOnly() {
        let nodes = WikiTree.nodes(notes: [note("A/one.md")], sort: .nameAscending)
        #expect(nodes.map(\.path) == ["A"])
    }

    @Test func emptyDirectoriesBecomeFolderNodes() throws {
        let nodes = WikiTree.nodes(
            notes: [note("A/one.md")],
            sort: .nameAscending,
            directories: ["Empty", "A/EmptyChild"]
        )

        #expect(nodes.map(\.path) == ["A", "Empty"])
        let a = try #require(nodes.first)
        #expect(a.children.map(\.path) == ["A/EmptyChild"])

        let empty = try #require(nodes.last)
        #expect(empty.notes.isEmpty)
        #expect(empty.noteCount == 0)
        #expect(empty.folderCount == 0)
    }

    @Test func aSingleDeepDirectoryCreatesTheWholeChain() throws {
        let nodes = WikiTree.nodes(
            notes: [],
            sort: .nameAscending,
            directories: ["X/Y/Z"]
        )

        #expect(nodes.map(\.path) == ["X"])
        let x = try #require(nodes.first)
        #expect(x.noteCount == 0)
        #expect(x.folderCount == 2)

        let y = try #require(x.children.first)
        #expect(y.path == "X/Y")
        #expect(y.children.map(\.path) == ["X/Y/Z"])
    }

    @Test func directoriesRespectTheBaseFolderAndSeparators() {
        let nodes = WikiTree.nodes(
            notes: [note("A/one.md")],
            base: "A",
            sort: .nameAscending,
            directories: ["A\\B", "A", "Other/C"]
        )

        #expect(nodes.map(\.path) == ["A/B"])
    }

    @Test func aDirectoryAndItsNotesShareOneFolderNode() {
        let nodes = WikiTree.nodes(
            notes: [note("A/one.md")],
            sort: .nameAscending,
            directories: ["A", "A/"]
        )

        #expect(nodes.count == 1)
        #expect(nodes[0].notes.map(\.title) == ["one"])
        #expect(nodes[0].noteCount == 1)
    }

    @Test func emptyFoldersFollowTheSortOrder() {
        let ascending = WikiTree.nodes(
            notes: [],
            sort: .nameAscending,
            directories: ["B", "A"]
        )
        let descending = WikiTree.nodes(
            notes: [],
            sort: .nameDescending,
            directories: ["B", "A"]
        )

        #expect(ascending.map(\.name) == ["A", "B"])
        #expect(descending.map(\.name) == ["B", "A"])
    }
}

@Suite struct WikiFrontmatterTests {
    @Test func parsesTopLevelPropertiesAndStripsTheBlock() {
        let text = """
        ---
        title: 演变史
        tags: [时间线, Timeline]
        status: "stable"
        nested:
          child: ignored
        ---

        # 演变史
        正文
        """

        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.map(\.key) == ["title", "tags", "status"])
        #expect(parsed.properties[0].value == "演变史")
        #expect(parsed.properties[1].value == "时间线 · Timeline")
        #expect(parsed.properties[2].value == "stable")
        #expect(parsed.body == "# 演变史\n正文")
    }

    @Test func notesWithoutFrontmatterAreLeftAlone() {
        let text = "# 标题\n正文"
        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.isEmpty)
        #expect(parsed.body == text)
    }

    @Test func unterminatedBlockIsTreatedAsBody() {
        let text = "---\ntitle: x\n正文"
        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.isEmpty)
        #expect(parsed.body == text)
    }

    @Test func crlfLineEndingsAreAccepted() {
        let text = "---\r\ntitle: x\r\n---\r\n正文"
        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.map(\.key) == ["title"])
        #expect(parsed.body == "正文")
    }

    @Test func commasInsideQuotedArrayItemsStayTogether() {
        let text = "---\ntags: [\"a, b\", c]\n---\n"
        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.first?.value == "a, b · c")
    }

    @Test func duplicateKeysStillHaveDistinctIdentities() {
        let text = "---\nkey: one\nkey: two\n---\n"
        let parsed = WikiFrontmatter.parse(text)
        #expect(parsed.properties.count == 2)
        #expect(Set(parsed.properties.map(\.id)).count == 2)
    }
}
