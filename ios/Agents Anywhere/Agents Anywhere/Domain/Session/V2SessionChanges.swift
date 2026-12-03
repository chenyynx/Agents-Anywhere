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

    var id: String { path }
    var isRenamed: Bool { status == "renamed" }
}

nonisolated struct V2SessionChangesResponse: Decodable, Hashable {
    let ok: Bool
    let result: V2SessionChanges?
    let error: V2RuntimeError?
}

nonisolated struct SessionChangesUnavailable: LocalizedError {
    var errorDescription: String? {
        String(localized: "当前环境不支持查看会话变更。")
    }
}
