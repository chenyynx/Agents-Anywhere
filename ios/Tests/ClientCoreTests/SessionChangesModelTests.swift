import Foundation
import Testing
@testable import ClientCore

@Suite struct SessionChangesModelTests {
    private func payload() throws -> V2SessionChanges {
        try decode([
            "isGit": true,
            "root": "/work/repo",
            "base": "HEAD~1",
            "files": [
                [
                    "path": "Sources/App.swift",
                    "status": "modified",
                    "added": 2,
                    "removed": 1,
                    "binary": false,
                    "patch": "@@ -1,2 +1,3 @@\n one\n-two\n+TWO\n+three\n",
                    "truncated": false,
                ]
            ],
            "fileCount": 1,
            "truncated": false,
        ])
    }

    @Test @MainActor func loadPublishesTheWorkspaceDiff() async throws {
        let value = try payload()
        let model = SessionChangesModel { value }

        await model.reload()

        guard case let .loaded(loaded) = model.phase else {
            Issue.record("expected a loaded phase")
            return
        }
        #expect(loaded.fileCount == 1)
        #expect(loaded.added == 2)
        #expect(loaded.removed == 1)
        #expect(loaded.files.first?.path == "Sources/App.swift")
    }

    @Test @MainActor func failureKeepsTheMessageAndCanRetry() async {
        struct Boom: LocalizedError {
            var errorDescription: String? { "git unavailable" }
        }
        var attempts = 0
        let model = SessionChangesModel {
            attempts += 1
            if attempts == 1 { throw Boom() }
            return try self.payload()
        }

        await model.reload()
        guard case let .failed(message) = model.phase else {
            Issue.record("expected a failed phase")
            return
        }
        #expect(message == "git unavailable")

        await model.reload()
        guard case .loaded = model.phase else {
            Issue.record("a retry must replace the failure")
            return
        }
    }
}
