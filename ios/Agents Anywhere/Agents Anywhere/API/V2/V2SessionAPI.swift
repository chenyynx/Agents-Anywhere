import Foundation

protocol V2SessionAPIProtocol {
    func setTakeover(sessionId: V2SessionID, enabled: Bool) async throws -> V2SessionTakeoverResponse
    func sync(sessionId: V2SessionID) async throws -> V2RuntimeActionResponse
    func listSessions(archived: Bool, cursor: String?) async throws -> V2SessionListResponse
    func sessionInventory() async throws -> V2SessionInventoryResponse
    func sessionMeta(sessionId: V2SessionID) async throws -> V2SessionMetaResponse
    func patchSessionMeta(sessionId: V2SessionID, request: V2SessionMetaPatchRequest) async throws -> V2SessionMetaResponse
    func createSession(request: V2SessionCreateRequest) async throws -> V2SessionCreateResponse
    func createAndStartSession(request: V2SessionCreateAndStartRequest) async throws -> V2SessionCreateResponse
    func markRead(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse
    func archive(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse
    func unarchive(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse
    func snapshot(sessionId: V2SessionID, limit: Int, excludeAgentChildren: Bool,
                  deferActivity: Bool) async throws -> V2SessionSnapshot
    func latestTimeline(sessionId: V2SessionID, limit: Int, excludeAgentChildren: Bool,
                        deferActivity: Bool) async throws -> V2SessionTimelinePage
    func timelineChanges(sessionId: V2SessionID, afterSeq: Int, limit: Int) async throws -> V2SessionTimelinePage
    func timelineHistory(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        limit: Int,
        excludeAgentChildren: Bool,
        deferActivity: Bool
    ) async throws -> V2SessionTimelinePage
    /// A history page cut at turn starts (`pageBy=turn`, server schema v2_52+): the
    /// newest `turns` whole turns below the cursor, so a step run is never
    /// split across pages. A server without the feature ignores the two
    /// parameters and answers a plain `limit` page with no `pageBy` echo;
    /// the caller reads `page.pagedByTurn` to tell the two apart.
    func timelineHistoryByTurn(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        turns: Int,
        fallbackLimit: Int
    ) async throws -> V2SessionTimelinePage
    /// One row's full payload, addressed by id. Exists because a deferred
    /// window carries summary rows: this read replaces one summary in place.
    /// 404 means the row does not exist (or the caller has no access to it).
    func timelineItem(sessionId: V2SessionID, itemId: V2TimelineItemID) async throws -> V2TimelineItem
    /// One SubAgent card's child rows (C3). The server may answer 422 when it
    /// does not implement `mode=children`; the caller treats that as "not
    /// supported", never as a retryable failure.
    func timelineChildren(
        sessionId: V2SessionID,
        parentItemId: String,
        beforeOrderSeq: Int?,
        limit: Int
    ) async throws -> V2SessionTimelinePage
    /// The session workspace's read-only diff for one scope (`branch` with a
    /// base/head pair, or `commit`). The server proxies to the connector's
    /// fixed-subcommand git service.
    func sessionChanges(
        sessionId: V2SessionID,
        query: V2SessionChangesQuery
    ) async throws -> V2SessionChangesResponse
    /// The Changes scope menu's data (`GET …/changes/scopes`).
    func sessionChangeScopes(sessionId: V2SessionID) async throws -> V2SessionChangeScopesResponse
}

extension V2SessionAPIProtocol {
    /// Test doubles and pre-Changes conformers have no workspace diff; the
    /// sheet shows its unavailable state instead of inventing rows.
    func sessionChanges(
        sessionId: V2SessionID,
        query: V2SessionChangesQuery
    ) async throws -> V2SessionChangesResponse {
        throw SessionChangesUnavailable()
    }

    /// Without the endpoint the menu stays hidden.
    func sessionChangeScopes(sessionId: V2SessionID) async throws -> V2SessionChangeScopesResponse {
        V2SessionChangeScopesResponse(ok: true, result: .unsupported, error: nil)
    }

    /// Test doubles and older conformers answer the plain page, which is
    /// exactly what a server without `pageBy=turn` does.
    func timelineHistoryByTurn(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        turns: Int,
        fallbackLimit: Int
    ) async throws -> V2SessionTimelinePage {
        try await timelineHistory(
            sessionId: sessionId, beforeOrderSeq: beforeOrderSeq, limit: fallbackLimit,
            excludeAgentChildren: true, deferActivity: true)
    }
}

struct V2SessionAPI: V2SessionAPIProtocol {
    let transport: any HTTPTransport

    func sessionInventory() async throws -> V2SessionInventoryResponse {
        try await transport.send(HTTPRequest<EmptyRequestBody, V2SessionInventoryResponse>(method: .get, path: "/sessions/list"))
    }

    func listSessions(archived: Bool = false, cursor: String? = nil) async throws -> V2SessionListResponse {
        var query = [URLQueryItem(name: "archived", value: String(archived)), URLQueryItem(name: "limit", value: "100")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let request = HTTPRequest<EmptyRequestBody, V2SessionListResponse>(method: .get, path: "/sessions", queryItems: query)
        return try await transport.send(request)
    }

    func sessionMeta(sessionId: V2SessionID) async throws -> V2SessionMetaResponse {
        let request = HTTPRequest<EmptyRequestBody, V2SessionMetaResponse>(
            method: .get,
            path: sessionPath(sessionId, suffix: "meta")
        )
        return try await transport.send(request)
    }

    func patchSessionMeta(
        sessionId: V2SessionID,
        request body: V2SessionMetaPatchRequest
    ) async throws -> V2SessionMetaResponse {
        let request = HTTPRequest<V2SessionMetaPatchRequest, V2SessionMetaResponse>(
            method: .patch,
            path: sessionPath(sessionId, suffix: "meta"),
            body: body
        )
        return try await transport.send(request)
    }

    func createSession(request body: V2SessionCreateRequest) async throws -> V2SessionCreateResponse {
        let request = HTTPRequest<V2SessionCreateRequest, V2SessionCreateResponse>(
            method: .post,
            path: "/sessions",
            body: body
        )
        return try await transport.send(request)
    }

    func createAndStartSession(request body: V2SessionCreateAndStartRequest) async throws -> V2SessionCreateResponse {
        let request = HTTPRequest<V2SessionCreateAndStartRequest, V2SessionCreateResponse>(
            method: .post,
            path: "/sessions/create-and-start",
            body: body
        )
        return try await transport.send(request)
    }

    func markRead(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse {
        try await bulkAction(path: "/sessions/read", sessionIds: sessionIds)
    }

    func archive(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse {
        try await bulkAction(path: "/sessions/archive", sessionIds: sessionIds)
    }

    func unarchive(sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse {
        try await bulkAction(path: "/sessions/unarchive", sessionIds: sessionIds)
    }

    func snapshot(sessionId: V2SessionID, limit: Int, excludeAgentChildren: Bool,
                  deferActivity: Bool) async throws -> V2SessionSnapshot {
        let request = HTTPRequest<EmptyRequestBody, V2SessionSnapshot>(
            method: .get,
            path: sessionPath(sessionId, suffix: "snapshot"),
            queryItems: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "excludeAgentChildren", value: String(excludeAgentChildren)),
                URLQueryItem(name: "deferActivity", value: String(deferActivity)),
            ]
        )
        return try await transport.send(request)
    }

    func latestTimeline(sessionId: V2SessionID, limit: Int, excludeAgentChildren: Bool,
                        deferActivity: Bool) async throws -> V2SessionTimelinePage {
        try await timeline(sessionId: sessionId, mode: .latest, limit: limit,
            excludeAgentChildren: excludeAgentChildren, deferActivity: deferActivity)
    }

    func timelineChanges(sessionId: V2SessionID, afterSeq: Int, limit: Int) async throws -> V2SessionTimelinePage {
        try await timeline(sessionId: sessionId, mode: .changes, afterSeq: afterSeq, limit: limit)
    }

    func timelineHistory(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        limit: Int,
        excludeAgentChildren: Bool,
        deferActivity: Bool
    ) async throws -> V2SessionTimelinePage {
        try await timeline(
            sessionId: sessionId,
            mode: .history,
            beforeOrderSeq: beforeOrderSeq,
            limit: limit,
            excludeAgentChildren: excludeAgentChildren,
            deferActivity: deferActivity
        )
    }

    func timelineHistoryByTurn(
        sessionId: V2SessionID,
        beforeOrderSeq: Int,
        turns: Int,
        fallbackLimit: Int
    ) async throws -> V2SessionTimelinePage {
        try await timeline(
            sessionId: sessionId,
            mode: .history,
            beforeOrderSeq: beforeOrderSeq,
            limit: fallbackLimit,
            excludeAgentChildren: true,
            deferActivity: true,
            turns: turns
        )
    }

    func timelineItem(sessionId: V2SessionID, itemId: V2TimelineItemID) async throws -> V2TimelineItem {
        let path = "/sessions/\(sessionId.v2URLPathComponentEncoded)/timeline/items/\(itemId.v2URLPathComponentEncoded)"
        return try await transport.send(HTTPRequest<EmptyRequestBody, V2TimelineItem>(method: .get, path: path))
    }

    func timelineChildren(
        sessionId: V2SessionID,
        parentItemId: String,
        beforeOrderSeq: Int?,
        limit: Int
    ) async throws -> V2SessionTimelinePage {
        try await timeline(
            sessionId: sessionId,
            mode: .children,
            beforeOrderSeq: beforeOrderSeq,
            limit: limit,
            parentItemId: parentItemId
        )
    }

    func setTakeover(sessionId: V2SessionID, enabled: Bool) async throws -> V2SessionTakeoverResponse {
        try await transport.send(HTTPRequest<EmptyRequestBody, V2SessionTakeoverResponse>(
            method: enabled ? .post : .delete, path: sessionPath(sessionId, suffix: "takeover")
        ))
    }

    func sync(sessionId: V2SessionID) async throws -> V2RuntimeActionResponse {
        try await transport.send(HTTPRequest<EmptyRequestBody, V2RuntimeActionResponse>(
            method: .post, path: sessionPath(sessionId, suffix: "sync")
        ))
    }

    private func bulkAction(path: String, sessionIds: [V2SessionID]) async throws -> V2SessionBulkActionResponse {
        let request = HTTPRequest<[V2SessionID], V2SessionBulkActionResponse>(
            method: .post,
            path: path,
            body: sessionIds
        )
        return try await transport.send(request)
    }

    private func timeline(
        sessionId: V2SessionID,
        mode: V2TimelineMode,
        afterSeq: Int? = nil,
        beforeOrderSeq: Int? = nil,
        limit: Int,
        excludeAgentChildren: Bool? = nil,
        deferActivity: Bool? = nil,
        parentItemId: String? = nil,
        turns: Int? = nil
    ) async throws -> V2SessionTimelinePage {
        var queryItems = [
            URLQueryItem(name: "mode", value: mode.rawValue),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let afterSeq {
            queryItems.append(URLQueryItem(name: "afterSeq", value: String(afterSeq)))
        }
        if let beforeOrderSeq {
            queryItems.append(URLQueryItem(name: "beforeOrderSeq", value: String(beforeOrderSeq)))
        }
        if let parentItemId {
            queryItems.append(URLQueryItem(name: "parentItemId", value: parentItemId))
        }
        // Only the reads that build the visible window opt in: the changes
        // (catch-up) read still carries child rows, which the panel and the
        // card's activity list render.
        if let excludeAgentChildren {
            queryItems.append(URLQueryItem(name: "excludeAgentChildren", value: String(excludeAgentChildren)))
        }
        // Deferred-activity summaries are a window read too: `changes` and
        // `children` must never ask for them, or the incremental feed would
        // carry rows that need a second read to be complete.
        if let deferActivity {
            queryItems.append(URLQueryItem(name: "deferActivity", value: String(deferActivity)))
        }
        // Turn-aligned pages: only honored by the server together with
        // excludeAgentChildren + deferActivity on latest/history; `limit`
        // stays in the query for a server that predates the parameter.
        if let turns {
            queryItems.append(URLQueryItem(name: "pageBy", value: "turn"))
            queryItems.append(URLQueryItem(name: "turns", value: String(turns)))
        }
        let request = HTTPRequest<EmptyRequestBody, V2SessionTimelinePage>(
            method: .get,
            path: sessionPath(sessionId, suffix: "timeline"),
            queryItems: queryItems
        )
        return try await transport.send(request)
    }

    func sessionChanges(
        sessionId: V2SessionID,
        query: V2SessionChangesQuery
    ) async throws -> V2SessionChangesResponse {
        let request = HTTPRequest<EmptyRequestBody, V2SessionChangesResponse>(
            method: .get,
            path: sessionPath(sessionId, suffix: "changes"),
            queryItems: query.queryItems
        )
        return try await transport.send(request)
    }

    func sessionChangeScopes(sessionId: V2SessionID) async throws -> V2SessionChangeScopesResponse {
        let request = HTTPRequest<EmptyRequestBody, V2SessionChangeScopesResponse>(
            method: .get,
            path: sessionPath(sessionId, suffix: "changes/scopes")
        )
        return try await transport.send(request)
    }

    private func sessionPath(_ sessionId: V2SessionID, suffix: String) -> String {
        "/sessions/\(sessionId.v2URLPathComponentEncoded)/\(suffix)"
    }
}
