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

    // MARK: - M4a scope menu

    /// Built at run time so the literal is plain ISO-8601 in the source.
    private let isoStamp = ["2026", "12", "04"].joined(separator: "-") + "T02:00:00Z"

    private func scopes() throws -> V2SessionChangeScopes {
        try decode([
            "supported": true,
            "isGit": true,
            "branch": "feat/x",
            "upstream": "origin/feat/x",
            "baseRef": "origin/core",
            "options": [
                ["id": "all", "source": "pushedCommitsAndOwnEdits", "base": "f0rk", "head": NSNull()],
                ["id": "ownEdits", "source": "ownEdits", "base": "HEAD", "head": NSNull()],
                ["id": "pushedCommits", "source": "pushedCommits", "base": "f0rk", "head": "cccc3333cccc3333cccc3333cccc3333cccc3333"],
                ["id": "broken"],
            ],
            "commits": [
                ["sha": "aaaa1111", "shortSha": "aaaa111", "subject": "two", "authorTime": isoStamp, "parents": ["bbbb2222"]],
                ["sha": "bbbb2222", "shortSha": "bbbb222", "subject": "one", "parents": ["f0rk"]],
            ],
            "commitsTruncated": false,
        ])
    }

    @Test func scopesDecodeDropsUnreadableOptions() throws {
        let value = try scopes()
        #expect(value.options.map(\.id) == ["all", "ownEdits", "pushedCommits"])
        #expect(value.commits.count == 2)
        #expect(value.offersChoice)
        let old: V2SessionChangeScopes = try decode(["supported": false])
        #expect(!old.offersChoice)
        #expect(!V2SessionChangeScopes.unsupported.offersChoice)
    }

    @Test func queriesCarryTheOptionRevisionsVerbatim() throws {
        let value = try scopes()
        let pushed = try #require(value.option("pushedCommits"))
        let names = V2SessionChangesQuery.option(pushed).queryItems.map { "\($0.name)=\($0.value ?? "")" }
        #expect(names == ["scope=branch", "base=f0rk", "head=cccc3333cccc3333cccc3333cccc3333cccc3333"])
        let commit = V2SessionChangesQuery.commit("aaaa1111").queryItems.map { "\($0.name)=\($0.value ?? "")" }
        #expect(commit == ["scope=commit", "commit=aaaa1111"])
        #expect(V2SessionChangesQuery.branchDefault.queryItems.map(\.name) == ["scope"])
    }

    @Test @MainActor func openLoadsTheDefaultDiffAndTheMenuOnce() async throws {
        let value = try payload()
        let menu = try scopes()
        var queries: [V2SessionChangesQuery] = []
        var menuReads = 0
        let model = SessionChangesModel(
            load: { query in queries.append(query); return value },
            loadScopes: { menuReads += 1; return menu }
        )

        await model.open()
        await model.open()

        #expect(queries == [.branchDefault, .branchDefault])
        #expect(menuReads == 1)
        #expect(model.source == "pushedCommitsAndOwnEdits")
        #expect(model.showsMenu)
    }

    @Test @MainActor func selectingAScopeReloadsWithItsQuery() async throws {
        let value = try payload()
        let menu = try scopes()
        var queries: [V2SessionChangesQuery] = []
        let model = SessionChangesModel(
            load: { query in queries.append(query); return value },
            loadScopes: { menu }
        )
        await model.open()

        let own = try #require(menu.option("ownEdits"))
        await model.select(.option(own))
        #expect(model.source == "ownEdits")
        #expect(model.isSelected(own))

        await model.select(.option(own))  // same scope: no second read
        let commit = try #require(menu.commits.first)
        await model.select(.commit(commit))
        #expect(model.source == "commit")

        let all = try #require(menu.option("all"))
        await model.select(.option(all))  // "all" is the default view
        #expect(model.selection == nil)

        #expect(queries == [
            .branchDefault,
            V2SessionChangesQuery(scope: "branch", base: "HEAD", head: nil),
            .commit("aaaa1111"),
            .branchDefault,
        ])
    }

    @Test @MainActor func aStaleReadNeverOverwritesTheNewerScope() async throws {
        let first = try payload()
        let second: V2SessionChanges = try decode([
            "isGit": true, "root": "/work/repo", "base": "HEAD",
            "files": [], "fileCount": 0, "truncated": false,
        ])
        let menu = try scopes()
        var gate: CheckedContinuation<Void, Never>?
        var calls = 0
        let model = SessionChangesModel(
            load: { _ in
                calls += 1
                if calls == 1 {
                    await withCheckedContinuation { gate = $0 }
                    return first
                }
                return second
            },
            loadScopes: { menu }
        )

        let slow = Task { await model.reload() }
        while gate == nil { await Task.yield() }
        let own = try #require(menu.option("ownEdits"))
        await model.select(.option(own))
        gate?.resume()
        await slow.value

        guard case let .loaded(shown) = model.phase else {
            Issue.record("expected a loaded phase")
            return
        }
        #expect(shown.fileCount == 0)
    }

    @Test @MainActor func aRebuiltNonGitDiffHidesTheMenu() async throws {
        let rebuilt: V2SessionChanges = try decode([
            "isGit": true, "root": "/home/ubuntu", "base": "turn",
            "files": [], "fileCount": 0, "truncated": false, "source": "cumulative",
        ])
        let model = SessionChangesModel(load: { _ in rebuilt }, loadScopes: { try! self.scopes() })
        await model.open()
        #expect(!model.showsMenu)
    }

    @Test @MainActor func anOlderServerKeepsTheFixedBranchView() async throws {
        let value = try payload()
        let model = SessionChangesModel(load: { _ in value }, loadScopes: { .unsupported })
        await model.open()
        #expect(!model.showsMenu)
        #expect(model.source == nil)
    }

    @Test @MainActor func aFailedScopeKeepsTheMenuAndCanReturnToAll() async throws {
        struct Gone: LocalizedError { var errorDescription: String? { "bad revision" } }
        let value = try payload()
        let menu = try scopes()
        let model = SessionChangesModel(
            load: { query in
                if query.scope == "commit" { throw Gone() }
                return value
            },
            loadScopes: { menu }
        )
        await model.open()
        let commit = try #require(menu.commits.first)
        await model.select(.commit(commit))

        guard case .failed = model.phase else {
            Issue.record("expected the commit read to fail")
            return
        }
        #expect(model.showsMenu)
        #expect(model.lastLoaded?.fileCount == 1)

        await model.select(nil)
        guard case .loaded = model.phase else {
            Issue.record("returning to all must load")
            return
        }
    }

    @Test @MainActor func retryRefetchesAMenuThatFailedToLoad() async throws {
        let value = try payload()
        let menu = try scopes()
        var menuReads = 0
        let model = SessionChangesModel(
            load: { _ in value },
            loadScopes: {
                menuReads += 1
                return menuReads == 1 ? .unsupported : menu
            }
        )
        await model.open()
        #expect(!model.showsMenu)
        await model.retry()
        #expect(menuReads == 2)
        #expect(model.showsMenu)
    }

    @Test @MainActor func onTheIntegrationBranchAllIsWorktreeOnly() async throws {
        let value = try payload()
        let menu: V2SessionChangeScopes = try decode([
            "supported": true, "isGit": true,
            "options": [["id": "all", "source": "pushedCommitsAndOwnEdits", "base": "HEAD"]],
            "commits": [],
        ])
        let model = SessionChangesModel(load: { _ in value }, loadScopes: { menu })
        await model.open()
        #expect(model.defaultIsWorktreeOnly)
        #expect(!model.showsMenu)
    }
}
