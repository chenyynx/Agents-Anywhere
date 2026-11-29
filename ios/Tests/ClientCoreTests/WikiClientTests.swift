import Foundation
import Testing
@testable import ClientCore

@Suite struct WikiClientTests {
    private func file(_ relative: String, links: [String]? = nil) -> V2WorkspaceWalkFile {
        V2WorkspaceWalkFile(
            path: "/vault/" + relative,
            relativePath: relative,
            name: (relative as NSString).lastPathComponent,
            size: 10,
            modifiedMs: 0,
            links: links
        )
    }

    private func dir(_ relative: String) -> V2WorkspaceWalkDir {
        V2WorkspaceWalkDir(path: "/vault/" + relative, relativePath: relative)
    }

    @Test func scanMapsNotesAndNormalizesDirectories() {
        let result = V2WorkspaceWalkResult(
            path: "/vault",
            files: [file("B.md"), file("A.md")],
            truncated: false,
            dirs: [dir("Empty"), dir("A\\B")]
        )

        let scan = WikiClient.scanResult(from: result)

        #expect(scan.notes.map(\.path) == ["A.md", "B.md"])
        #expect(scan.notes.map(\.title) == ["A", "B"])
        #expect(scan.directories == ["Empty", "A/B"])
    }

    @Test func graphMapsLinksByRelativePathAndForwardsTruncation() {
        let result = V2WorkspaceWalkResult(
            path: "/vault",
            files: [file("A.md", links: ["B"]), file("B.md")],
            truncated: true,
            dirs: nil
        )

        let graph = WikiClient.graphData(from: result)

        #expect(graph.nodes.map(\.path) == ["A.md", "B.md"])
        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1]])
        #expect(graph.truncated)
    }

    @Test func backslashRelativePathsAreNormalized() {
        let result = V2WorkspaceWalkResult(
            path: "/vault",
            files: [file("sub\\A.md", links: ["B"]), file("B.md")],
            truncated: false,
            dirs: [dir("sub\\Empty")]
        )

        let graph = WikiClient.graphData(from: result)
        #expect(graph.nodes.map(\.path) == ["B.md", "sub/A.md"])
        #expect(graph.edges.map { [$0.a, $0.b] } == [[0, 1]])

        let scan = WikiClient.scanResult(from: result)
        #expect(scan.directories == ["sub/Empty"])
    }

    @Test func missingLinkListsProduceNoEdges() {
        let result = V2WorkspaceWalkResult(
            path: "/vault",
            files: [file("A.md"), file("B.md")],
            truncated: false,
            dirs: nil
        )

        let graph = WikiClient.graphData(from: result)
        #expect(graph.edges.isEmpty)
    }
}
