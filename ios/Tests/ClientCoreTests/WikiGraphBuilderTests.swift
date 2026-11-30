import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiGraphBuilderTests {
    private func note(_ path: String, title: String? = nil) -> WikiNoteSummary {
        let name = (path as NSString).lastPathComponent
        return WikiNoteSummary(
            path: path,
            title: title ?? (name as NSString).deletingPathExtension,
            modified: Date(timeIntervalSince1970: 0),
            size: 0
        )
    }

    @Test func topicsUseTheTopFolderAndRootNotesGetTheirOwnTopic() {
        let notes = [
            note("Note.md"),
            note("Projects/Alpha.md"),
            note("Projects/Beta.md"),
            note("Reading/Gamma.md")
        ]

        let graph = WikiGraphBuilder.build(notes: notes, links: [:])

        #expect(graph.nodes.map(\.topic) == ["", "Projects", "Projects", "Reading"])
        #expect(graph.topics == ["", "Projects", "Reading"])
        #expect(WikiGraphBuilder.rootTopic == "")
        #expect(WikiGraphBuilder.topicDisplayName("") == String(localized: "根层"))
    }

    @Test func pathAndTitleLinksResolveAndEdgesDedupe() {
        let notes = [note("A.md"), note("Folder/B.md"), note("C.md")]
        let links = [
            // "Folder/B", "b.md" (title) and "Folder/B.md" all resolve to B.
            "A.md": ["Folder/B", "b.md", "Folder/B.md"],
            "Folder/B.md": ["A"],
            "C.md": ["C.md", "missing"]
        ]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.nodes.count == 3)
        #expect(graph.edges.count == 1)
        #expect(graph.edges.first == WikiGraphEdge(a: 0, b: 1))
        #expect(graph.nodes[0].outbound == [1])
        #expect(graph.nodes[0].inbound == [1])
        #expect(graph.nodes[1].outbound == [0])
        #expect(graph.nodes[1].inbound == [0])
        #expect(graph.nodes[2].outbound.isEmpty)
        #expect(graph.nodes[2].inbound.isEmpty)
        #expect(graph.nodes.map(\.degree) == [1, 1, 0])
    }

    @Test func danglingTargetsAreIgnored() {
        let notes = [note("A.md"), note("B.md")]
        let links = [
            "A.md": ["Ghost", "Ghost.md", "B"],
            "B.md": ["Missing/Note"]
        ]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.nodes.map(\.path) == ["A.md", "B.md"])
        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1]])
        #expect(graph.nodes[0].outbound == [1])
        #expect(graph.nodes[1].outbound.isEmpty)
        #expect(graph.backlinks == [1: [0]])
    }

    @Test func backlinksListSourcesPerTarget() {
        let notes = [note("A.md"), note("B.md"), note("C.md")]
        let links = [
            "A.md": ["B"],
            "B.md": ["A"],
            "C.md": ["B"]
        ]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.nodes[1].inbound == [0, 2])
        // A -> B, B -> A, C -> B: A and C both link to B; C has no backlinks.
        #expect(graph.backlinks[0] == [1])
        #expect(graph.backlinks[1] == [0, 2])
        #expect(graph.backlinks[2] == nil)
        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1], [1, 2]])
    }

    @Test func pathMatchWinsOverTitleMatch() {
        // X.md's title is "B", and B.md exists by path. A link to "B" must
        // resolve by path (B.md) before falling back to the title (X.md).
        let notes = [note("X.md", title: "B"), note("B.md", title: "Other")]
        let links = ["X.md": ["B"]]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1]])
    }

    @Test func emptyInputProducesAnEmptyGraph() {
        let graph = WikiGraphBuilder.build(notes: [], links: [:])

        #expect(graph.nodes.isEmpty)
        #expect(graph.edges.isEmpty)
        #expect(graph.topics.isEmpty)
        #expect(graph.hub == nil)
        #expect(graph.backlinks.isEmpty)
    }

    @Test func missingLinkListsAndBackslashPathsAreTolerated() {
        let notes = [note("Folder\\A.md"), note("Folder/B.md")]
        let links = ["Folder\\A.md": ["folder/b"]]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.nodes.map(\.path) == ["Folder/A.md", "Folder/B.md"])
        #expect(graph.nodes.map(\.topic) == ["Folder", "Folder"])
        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1]])
        #expect(graph.nodes[1].degree == 1)
    }
}

@Suite struct WikiGraphWalkDTOTests {
    @Test func decodesLinksAndDirectories() throws {
        let json = """
        {
          "ok": true,
          "result": {
            "path": "/vault",
            "truncated": false,
            "files": [
              {
                "path": "/vault/A.md",
                "relativePath": "A.md",
                "name": "A.md",
                "size": 12,
                "modifiedMs": 1700000000000,
                "links": ["B", "Folder/C.md"]
              }
            ],
            "dirs": [
              { "path": "/vault/Empty", "relativePath": "Empty" }
            ]
          }
        }
        """

        let response = try JSONDecoder().decode(V2WorkspaceWalkResponse.self, from: Data(json.utf8))
        let result = try #require(response.result)
        #expect(result.files.first?.links == ["B", "Folder/C.md"])
        #expect(result.dirs?.map(\.relativePath) == ["Empty"])
    }

    @Test func decodesOlderResponsesWithoutTheOptionalFields() throws {
        let json = """
        { "ok": true, "result": { "path": ".", "truncated": false, "files": [] } }
        """

        let response = try JSONDecoder().decode(V2WorkspaceWalkResponse.self, from: Data(json.utf8))
        let result = try #require(response.result)
        #expect(result.dirs == nil)
        #expect(result.files.isEmpty)
    }

    @Test func requestEncodesTheOptInFlags() throws {
        let request = V2WorkspaceWalkRequest(
            path: ".",
            extensions: ["md"],
            maxFiles: 20_000,
            skipHidden: true,
            includeLinks: true,
            includeDirs: true
        )

        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
        let dictionary = try #require(object as? [String: Any])
        #expect(dictionary["includeLinks"] as? Bool == true)
        #expect(dictionary["includeDirs"] as? Bool == true)
    }

    @Test func inboundNodesAnswersTheBacklinksSection() {
        let notes = [note("A.md"), note("B.md"), note("Folder/C.md")]
        let links = [
            "A.md": ["B", "Folder/C"],
            "Folder/C.md": ["A.md"]
        ]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.inboundNodes(for: "B.md").map(\.path) == ["A.md"])
        #expect(graph.inboundNodes(for: "Folder/C.md").map(\.path) == ["A.md"])
        #expect(graph.inboundNodes(for: "A.md").map(\.path) == ["Folder/C.md"])
        #expect(graph.inboundNodes(for: "Missing.md").isEmpty)
    }

    @Test func inboundNodesToleratesBackslashPaths() {
        let notes = [note("A.md"), note("Folder\\B.md")]
        let links = ["A.md": ["Folder/B"]]

        let graph = WikiGraphBuilder.build(notes: notes, links: links)

        #expect(graph.inboundNodes(for: "Folder\\B.md").map(\.path) == ["A.md"])
    }
}
