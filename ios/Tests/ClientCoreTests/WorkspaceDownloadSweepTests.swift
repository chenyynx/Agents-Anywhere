import Foundation
import Testing
@testable import ClientCore

@Suite struct WorkspaceDownloadSweepTests {
    private func sandbox() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aa-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func launchSweepRemovesLeftoverExportsOnly() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let leftover = root.appendingPathComponent("aa-file-\(UUID().uuidString)", isDirectory: true)
        let live = root.appendingPathComponent("aa-file-\(UUID().uuidString)", isDirectory: true)
        let unrelated = root.appendingPathComponent("other-folder", isDirectory: true)
        for folder in [leftover, live, unrelated] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("file.txt"))
        }
        // A plain file with the prefix is not an export directory.
        let strayFile = root.appendingPathComponent("aa-file-note.txt")
        try Data("x".utf8).write(to: strayFile)

        let removed = WorkspaceDownloadedFile.sweepLeftovers(in: root, excluding: [live])
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FileManager.default.fileExists(atPath: live.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(FileManager.default.fileExists(atPath: strayFile.path))
    }

    /// An export this process made before the detached launch sweep ran is
    /// not a leftover: only folders created before the launch go.
    @Test func launchSweepKeepsExportsCreatedAfterLaunch() throws {
        let root = try sandbox()
        defer { try? FileManager.default.removeItem(at: root) }
        let leftover = root.appendingPathComponent("aa-file-\(UUID().uuidString)", isDirectory: true)
        let fresh = root.appendingPathComponent("aa-file-\(UUID().uuidString)", isDirectory: true)
        for folder in [leftover, fresh] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-3_600)],
                                              ofItemAtPath: leftover.path)
        let removed = WorkspaceDownloadedFile.sweepLeftovers(
            in: root, createdBefore: Date().addingTimeInterval(-60))
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }
}
