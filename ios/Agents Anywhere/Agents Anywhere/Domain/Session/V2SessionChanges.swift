import Foundation

/// The session workspace's branch diff, as served by the Changes endpoint.
///
/// This is deliberately not the turn's `lineStat`: the pill counts what the
/// turn's tool calls changed, while this page answers the official
/// `DiffComparison { base, head }` question — the repository's branch diff.
nonisolated struct V2SessionChanges: Decodable, Hashable {
    let isGit: Bool
    let root: String
    let base: String
    let head: String?
    let files: [V2FileDiff]
    let fileCount: Int
    let truncated: Bool
    /// `cumulative` / `turn` when the server rebuilt a non-git session's diff
    /// from its file-change rows (PR #50); nil for a git diff.
    var source: String?
    /// `commit` for a single-commit diff (`scope=commit`), `turn` for one
    /// turn's own edits (`scope=turn`), otherwise nil.
    var scope: String?
    var commit: String?
    /// The turn a `scope=turn` page shows (`source.turnId`); nil when the
    /// session has no turn with file changes.
    var turn: String?
    /// M4b part 1: the files merged from outside the repository may be
    /// incomplete (`outsideIncomplete`), or the session has more file-change
    /// rows than the server reads (`outsideWindowed`). Absent means false.
    var outsideIncomplete: Bool?
    var outsideWindowed: Bool?

    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }
    var isEmpty: Bool { files.isEmpty }
}

nonisolated struct V2FileDiff: Decodable, Hashable, Identifiable {
    let path: String
    let oldPath: String?
    let status: String
    let added: Int
    let removed: Int
    let binary: Bool
    let patch: String
    let truncated: Bool
    /// `cumulative` / `turn` for an entry rebuilt from the session's own
    /// edits instead of read from git (M4b); nil for a git file.
    var source: String?
    /// The entry does not come from the repository's `git diff`.
    var outsideRepo: Bool?
    /// Inside the repository's tree but hidden by `.gitignore`; such an
    /// entry also carries `outsideRepo`, and must not be labelled as
    /// outside the repository.
    var ignored: Bool?

    var id: String { path }
    var isRenamed: Bool { status == "renamed" }
}

/// One Changes read: which scope, and the exact revisions to send.
///
/// The client never composes git revisions: `branch` reads take the
/// `base`/`head` pair a scope option carries verbatim (nil = the server's
/// default fork point), and `commit` reads name a SHA from the scope menu.
nonisolated struct V2SessionChangesQuery: Hashable {
    var scope: String = "branch"
    var base: String?
    var head: String?
    var commit: String?
    var turn: String?

    static let branchDefault = V2SessionChangesQuery()

    static func option(_ option: V2SessionChangeScopes.Option) -> Self {
        V2SessionChangesQuery(scope: "branch", base: option.base, head: option.head)
    }

    static func commit(_ sha: String) -> Self {
        V2SessionChangesQuery(scope: "commit", commit: sha)
    }

    /// One turn's own edits; nil asks the server for the newest turn.
    static func turn(_ id: String?) -> Self {
        V2SessionChangesQuery(scope: "turn", turn: id)
    }

    var queryItems: [URLQueryItem] {
        var items = [URLQueryItem(name: "scope", value: scope)]
        if let base, !base.isEmpty { items.append(URLQueryItem(name: "base", value: base)) }
        if let head, !head.isEmpty { items.append(URLQueryItem(name: "head", value: head)) }
        if let commit, !commit.isEmpty { items.append(URLQueryItem(name: "commit", value: commit)) }
        if let turn, !turn.isEmpty { items.append(URLQueryItem(name: "turn", value: turn)) }
        return items
    }
}

/// What the Changes scope menu can offer (`GET …/changes/scopes`).
///
/// Mirrors the official `ScopeMenu { base, head, commit, commitsRow }`
/// structure; the base/head pairs are computed by the connector.
/// `supported == false` comes from a connector or server that predates the
/// menu: the sheet then keeps the fixed branch view.
nonisolated struct V2SessionChangeScopes: Decodable, Hashable {
    nonisolated struct Option: Decodable, Hashable, Identifiable {
        /// `all` | `ownEdits` | `pushedCommits`.
        let id: String
        /// Official source annotation: `pushedCommitsAndOwnEdits` |
        /// `ownEdits` | `pushedCommits`.
        let source: String
        let base: String?
        let head: String?
    }

    nonisolated struct Commit: Decodable, Hashable, Identifiable {
        let sha: String
        let shortSha: String
        let subject: String
        let authorTime: String?
        let parents: [String]

        var id: String { sha }
    }

    /// A turn with file changes, for the "本轮编辑" scope (M4b part 2). The
    /// server reads it from its own timeline, so it is there even when the
    /// connector predates `git.scopes`.
    nonisolated struct Turn: Decodable, Hashable, Identifiable {
        /// The Runtime turn id (`source.turnId`), sent back verbatim.
        let id: String
        let fileCount: Int
        let startedAt: String?
        let endedAt: String?
        /// Some of this turn's older rows may lie beyond the server's row
        /// window (the server sets it whenever it cannot prove otherwise).
        let partial: Bool?
    }

    let supported: Bool
    var isGit: Bool = false
    var branch: String?
    var upstream: String?
    var baseRef: String?
    var options: [Option] = []
    var commits: [Commit] = []
    var commitsTruncated: Bool = false
    /// The server understands `scope=turn`; `turns` is newest first.
    var turnScope: Bool = false
    var turns: [Turn] = []
    var turnsTruncated: Bool = false

    static let unsupported = V2SessionChangeScopes(supported: false)

    init(supported: Bool) { self.supported = supported }

    private enum CodingKeys: String, CodingKey {
        case supported, isGit, branch, upstream, baseRef, options, commits, commitsTruncated
        case turnScope, turns, turnsTruncated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        isGit = try c.decodeIfPresent(Bool.self, forKey: .isGit) ?? false
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        upstream = try c.decodeIfPresent(String.self, forKey: .upstream)
        baseRef = try c.decodeIfPresent(String.self, forKey: .baseRef)
        // An option or commit the client cannot read is dropped, not fatal:
        // the menu shows fewer entries instead of failing the sheet.
        options = (try? c.decodeIfPresent([Lossy<Option>].self, forKey: .options))?
            .compactMap(\.value) ?? []
        commits = (try? c.decodeIfPresent([Lossy<Commit>].self, forKey: .commits))?
            .compactMap(\.value) ?? []
        commitsTruncated = try c.decodeIfPresent(Bool.self, forKey: .commitsTruncated) ?? false
        turnScope = (try? c.decodeIfPresent(Bool.self, forKey: .turnScope)) ?? false
        turns = (try? c.decodeIfPresent([Lossy<Turn>].self, forKey: .turns))?
            .compactMap(\.value) ?? []
        turnsTruncated = (try? c.decodeIfPresent(Bool.self, forKey: .turnsTruncated)) ?? false
    }

    /// Whether the "本轮编辑" item can be offered: a server without
    /// `scope=turn` sends neither key.
    var offersTurns: Bool { turnScope && !turns.isEmpty }

    /// The menu is worth drawing only when it offers a real choice.
    var offersChoice: Bool {
        (supported && isGit && (options.count > 1 || !commits.isEmpty)) || offersTurns
    }

    func option(_ id: String) -> Option? { options.first { $0.id == id } }
}

private nonisolated struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

nonisolated struct V2SessionChangeScopesResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2SessionChangeScopes?
    let error: V2RuntimeError?
}

nonisolated struct V2SessionChangesResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2SessionChanges?
    let error: V2RuntimeError?
}

/// A `scope=turn` read for a turn the server no longer holds in its window.
nonisolated struct SessionTurnChangesGone: LocalizedError {
    var errorDescription: String? {
        String(localized: "这一轮的编辑已不在最近的记录里。")
    }
}

nonisolated struct SessionChangesUnavailable: LocalizedError {
    var errorDescription: String? {
        String(localized: "当前环境不支持查看会话变更。")
    }
}
