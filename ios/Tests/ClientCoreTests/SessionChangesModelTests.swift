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

    // MARK: - M4b part 2: the turn scope

    private func turnScopes(supported: Bool = true, isGit: Bool = true) throws -> V2SessionChangeScopes {
        let options: [[String: Any]] = supported
            ? [["id": "all", "source": "pushedCommitsAndOwnEdits", "base": "f0rk", "head": NSNull()]]
            : []
        return try decode([
            "supported": supported,
            "isGit": isGit,
            "options": options,
            "commits": [],
            "turnScope": true,
            "turns": [
                ["id": "t2", "fileCount": 2, "startedAt": "2026-12-04T02:00:00.123456Z",
                 "endedAt": "2026-12-04T02:01:00.5Z", "partial": false],
                ["id": "t1", "fileCount": 1, "startedAt": NSNull(), "endedAt": NSNull()],
                ["fileCount": 3],
            ],
            "turnsTruncated": true,
        ])
    }

    private func turnPayload() throws -> V2SessionChanges {
        try decode([
            "isGit": true, "root": "/work", "base": "turn",
            "files": [[
                "path": "repo/a.ts", "status": "modified", "added": 1, "removed": 1,
                "binary": false, "patch": "@@ -1 +1 @@\n-a\n+b\n", "truncated": false,
                "source": "turn",
            ]],
            "fileCount": 1, "truncated": false, "scope": "turn", "turn": "t2",
        ])
    }

    @Test func turnsDecodeAndOfferTheMenuEvenWithoutGitScopes() throws {
        let value = try turnScopes()
        #expect(value.turns.map(\.id) == ["t2", "t1"])
        #expect(value.turnsTruncated)
        #expect(value.offersTurns)
        #expect(value.offersChoice)
        let old = try turnScopes(supported: false, isGit: false)
        #expect(old.offersChoice)
        let noTurns: V2SessionChangeScopes = try decode(["supported": false, "turnScope": true, "turns": []])
        #expect(!noTurns.offersChoice)
        let olderServer: V2SessionChangeScopes = try decode([
            "supported": true, "isGit": true,
            "options": [["id": "all", "source": "pushedCommitsAndOwnEdits", "base": "HEAD"]],
            "turns": [["id": "t1", "fileCount": 1]],
        ])
        // No `turnScope` capability: the server cannot answer `scope=turn`.
        #expect(!olderServer.offersTurns)
        #expect(!olderServer.offersChoice)
    }

    @Test func turnQueryNamesTheTurn() {
        let named = V2SessionChangesQuery.turn("t2").queryItems.map { "\($0.name)=\($0.value ?? "")" }
        #expect(named == ["scope=turn", "turn=t2"])
        let newest = V2SessionChangesQuery.turn(nil).queryItems.map { "\($0.name)=\($0.value ?? "")" }
        #expect(newest == ["scope=turn"])
    }

    @Test @MainActor func selectingATurnKeepsTheMenuOverItsPage() async throws {
        let value = try payload()
        let turnPage = try turnPayload()
        let menu = try turnScopes()
        var queries: [V2SessionChangesQuery] = []
        let model = SessionChangesModel(
            load: { query in
                queries.append(query)
                return query.scope == "turn" ? turnPage : value
            },
            loadScopes: { menu }
        )
        await model.open()
        let latest = try #require(model.latestTurn)
        #expect(latest.id == "t2")
        #expect(model.olderTurns.map(\.id) == ["t1"])

        await model.select(.turn(latest))

        #expect(model.isSelected(latest))
        #expect(model.source == "turn")
        #expect(model.showsMenu)
        #expect(model.lastLoaded?.turn == "t2")
        #expect(model.lastLoaded?.files.first?.source == "turn")
        let older = try #require(model.olderTurns.first)
        await model.select(.turn(older))
        #expect(!model.isSelected(latest))
        await model.select(nil)
        #expect(queries == [.branchDefault, .turn("t2"), .turn("t1"), .branchDefault])
    }

    @Test @MainActor func withoutGitScopesTheMenuOffersAllAndTheTurns() async throws {
        let rebuilt: V2SessionChanges = try decode([
            "isGit": true, "root": "/home/ubuntu", "base": "turn",
            "files": [], "fileCount": 0, "truncated": false, "source": "cumulative",
        ])
        let menu = try turnScopes(supported: false, isGit: false)
        let model = SessionChangesModel(load: { _ in rebuilt }, loadScopes: { menu })
        await model.open()
        #expect(model.showsMenu)
        #expect(model.menuOptions.map(\.id) == ["all"])
        #expect(model.source == nil)
        let all = try #require(model.menuOptions.first)
        #expect(model.isSelected(all))
    }

    @Test @MainActor func aFailedTurnReadCanReturnToAll() async throws {
        let value = try payload()
        let menu = try turnScopes()
        let model = SessionChangesModel(
            load: { query in
                if query.scope == "turn" { throw SessionTurnChangesGone() }
                return value
            },
            loadScopes: { menu }
        )
        await model.open()
        let latest = try #require(model.latestTurn)
        await model.select(.turn(latest))
        guard case let .failed(message) = model.phase else {
            Issue.record("expected the turn read to fail")
            return
        }
        #expect(message == SessionTurnChangesGone().errorDescription)
        #expect(model.showsMenu)
        await model.select(nil)
        guard case .loaded = model.phase else {
            Issue.record("returning to all must load")
            return
        }
    }

    @Test @MainActor func theBandTurnIsThisTurnEvenWhenTheServerListsAnotherFirst() async throws {
        // A background agent's late child rows can make an older turn the
        // server's newest; the band's own turn must still be "本轮编辑".
        let value = try payload()
        let menu = try turnScopes()
        var queries: [V2SessionChangesQuery] = []
        let model = SessionChangesModel(
            load: { query in
                queries.append(query)
                return value
            },
            loadScopes: { menu },
            currentTurnId: "t1"
        )
        await model.open()
        let latest = try #require(model.latestTurn)
        #expect(latest.id == "t1")
        #expect(latest.fileCount == 1)
        #expect(model.olderTurns.map(\.id) == ["t2"])
        await model.select(.turn(latest))
        #expect(model.isSelected(latest))
        #expect(queries == [.branchDefault, .turn("t1")])
    }

    @Test @MainActor func aBandTurnTheServerDidNotListIsStillReadByItsID() async throws {
        // Never swapped for the server's newest turn: the read names the
        // band's turn, and a gone turn fails as such instead of showing
        // another turn under "本轮编辑".
        let value = try payload()
        let menu = try turnScopes()
        var queries: [V2SessionChangesQuery] = []
        let model = SessionChangesModel(
            load: { query in
                queries.append(query)
                if query.scope == "turn" { throw SessionTurnChangesGone() }
                return value
            },
            loadScopes: { menu },
            currentTurnId: "t9"
        )
        await model.open()
        let latest = try #require(model.latestTurn)
        #expect(latest.id == "t9")
        #expect(model.olderTurns.map(\.id) == ["t2", "t1"])
        await model.select(.turn(latest))
        #expect(queries == [.branchDefault, .turn("t9")])
        guard case let .failed(message) = model.phase else {
            Issue.record("expected the gone turn to fail")
            return
        }
        #expect(message == SessionTurnChangesGone().errorDescription)
    }

    @Test @MainActor func withoutABandTurnTheServersNewestIsThisTurn() async throws {
        let value = try payload()
        let menu = try turnScopes()
        let model = SessionChangesModel(load: { _ in value }, loadScopes: { menu },
                                        currentTurnId: nil)
        await model.open()
        #expect(model.latestTurn?.id == "t2")
        #expect(model.olderTurns.map(\.id) == ["t1"])
    }

    @Test @MainActor func aBandTurnNeedsAServerThatReadsTurns() async throws {
        let value = try payload()
        let olderServer: V2SessionChangeScopes = try decode([
            "supported": true, "isGit": true,
            "options": [["id": "all", "source": "pushedCommitsAndOwnEdits", "base": "HEAD"]],
            "turns": [["id": "t1", "fileCount": 1]],
        ])
        let model = SessionChangesModel(load: { _ in value }, loadScopes: { olderServer },
                                        currentTurnId: "t1")
        await model.open()
        #expect(model.latestTurn == nil)
        #expect(model.olderTurns.isEmpty)
    }

    @Test @MainActor func onlyTurnNotFoundReadsAsAGoneTurn() {
        let gone = HTTPError.server(statusCode: 404, message: "turn not found",
                                    detail: .string("turn not found"))
        let noSession = HTTPError.server(statusCode: 404, message: "session not found",
                                         detail: .string("session not found"))
        let bare = HTTPError.server(statusCode: 404, message: "Not Found")
        #expect(V2SessionDetailService.changesNotFound(gone, query: .turn("t1"))
                is SessionTurnChangesGone)
        #expect(V2SessionDetailService.changesNotFound(gone, query: .turn(nil))
                is SessionTurnChangesGone)
        // A deleted session is not an aged-out turn.
        #expect(V2SessionDetailService.changesNotFound(noSession, query: .turn("t1"))
                is SessionChangesUnavailable)
        #expect(V2SessionDetailService.changesNotFound(bare, query: .turn("t1"))
                is SessionChangesUnavailable)
        #expect(V2SessionDetailService.changesNotFound(gone, query: .branchDefault)
                is SessionChangesUnavailable)
    }

    @Test func mergedFilesAndOutsideFlagsDecode() throws {
        let value: V2SessionChanges = try decode([
            "isGit": true, "root": "/work/repo", "base": "abc",
            "files": [
                ["path": "src/a.ts", "status": "modified", "added": 1, "removed": 1,
                 "binary": false, "patch": "", "truncated": false],
                ["path": "/home/u/n.md", "status": "modified", "added": 1, "removed": 0,
                 "binary": false, "patch": "", "truncated": false,
                 "source": "cumulative", "outsideRepo": true],
                ["path": "/work/repo/.env", "status": "modified", "added": 1, "removed": 1,
                 "binary": false, "patch": "", "truncated": false,
                 "source": "turn", "outsideRepo": true, "ignored": true],
            ],
            "fileCount": 3, "truncated": false, "outsideIncomplete": true,
        ])
        #expect(value.files.map(\.outsideRepo) == [nil, true, true])
        #expect(value.files.map(\.ignored) == [nil, nil, true])
        #expect(value.files[1].source == "cumulative")
        #expect(value.outsideIncomplete == true)
        #expect(value.outsideWindowed == nil)
        #expect(value.turn == nil)
    }
}
