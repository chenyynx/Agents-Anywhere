import Foundation

protocol V2RuntimeAPIProtocol {
    func state(sessionId: V2SessionID) async throws -> V2RuntimeStateResponse
    func capabilities(sessionId: V2SessionID) async throws -> V2RuntimeCapabilityResponse
    func modelCatalog(sessionId: V2SessionID) async throws -> V2ModelCatalogResponse
    func permissionCatalog(sessionId: V2SessionID) async throws -> V2PermissionCatalogResponse
    func contextUsage(sessionId: V2SessionID, detail: V2ContextUsageDetail) async throws -> V2ContextUsageResponse
    func updateSelections(sessionId: V2SessionID, request: V2RuntimeSelectionUpdateRequest) async throws -> V2RuntimeSelectionUpdateResponse
    func commands(sessionId: V2SessionID) async throws -> V2RuntimeCommandListResponse
    func executeCommand(sessionId: V2SessionID, request: V2RuntimeCommandExecuteRequest) async throws -> V2RuntimeCommandExecuteResponse
    func sendMessage(sessionId: V2SessionID, request: V2RuntimeMessageSendRequest) async throws -> V2RuntimeActionResponse
    func steer(sessionId: V2SessionID, request: V2RuntimeSteerRequest) async throws -> V2RuntimeActionResponse
    func interrupt(sessionId: V2SessionID, preserveBackground: Bool) async throws -> V2RuntimeActionResponse
    func stopSubagent(sessionId: V2SessionID, taskId: String) async throws -> V2RuntimeActionResponse
    func notices(sessionId: V2SessionID) async throws -> V2RuntimeNoticeSnapshot
    func respondToNotice(sessionId: V2SessionID, noticeId: V2NoticeID, request: V2RuntimeNoticeRespondRequest) async throws -> V2RuntimeActionResponse
}

struct V2RuntimeAPI: V2RuntimeAPIProtocol {
    let transport: any HTTPTransport

    func state(sessionId: V2SessionID) async throws -> V2RuntimeStateResponse {
        try await get(sessionId: sessionId, suffix: "state", timeout: V2CatchUpReadTimeout.seconds)
    }

    func capabilities(sessionId: V2SessionID) async throws -> V2RuntimeCapabilityResponse {
        try await get(sessionId: sessionId, suffix: "capabilities", timeout: V2CatchUpReadTimeout.seconds)
    }

    func modelCatalog(sessionId: V2SessionID) async throws -> V2ModelCatalogResponse {
        try await get(sessionId: sessionId, suffix: "catalogs/model")
    }

    func permissionCatalog(sessionId: V2SessionID) async throws -> V2PermissionCatalogResponse {
        try await get(sessionId: sessionId, suffix: "catalogs/permission")
    }

    /// The runtime's own context-window answer. `detail=summary` is the cheap
    /// read the ring uses; `detail=full` runs the runtime's per-category
    /// counting pass and is asked for only when the sheet opens.
    func contextUsage(
        sessionId: V2SessionID,
        detail: V2ContextUsageDetail
    ) async throws -> V2ContextUsageResponse {
        let request = HTTPRequest<EmptyRequestBody, V2ContextUsageResponse>(
            method: .get,
            path: runtimePath(sessionId, suffix: "context-usage"),
            queryItems: [URLQueryItem(name: "detail", value: detail.rawValue)]
        )
        return try await transport.send(request)
    }

    func updateSelections(
        sessionId: V2SessionID,
        request body: V2RuntimeSelectionUpdateRequest
    ) async throws -> V2RuntimeSelectionUpdateResponse {
        try await send(sessionId: sessionId, suffix: "selections", method: .patch, body: body)
    }

    func commands(sessionId: V2SessionID) async throws -> V2RuntimeCommandListResponse {
        // `includeSkills` is opt-in: the autocomplete card renders CLI skills
        // as insert rows, while older clients keep the action-only catalog.
        let request = HTTPRequest<EmptyRequestBody, V2RuntimeCommandListResponse>(
            method: .get,
            path: runtimePath(sessionId, suffix: "commands"),
            queryItems: [URLQueryItem(name: "includeSkills", value: "true")]
        )
        return try await transport.send(request)
    }

    func executeCommand(
        sessionId: V2SessionID,
        request body: V2RuntimeCommandExecuteRequest
    ) async throws -> V2RuntimeCommandExecuteResponse {
        try await send(sessionId: sessionId, suffix: "commands", method: .post, body: body)
    }

    func sendMessage(
        sessionId: V2SessionID,
        request body: V2RuntimeMessageSendRequest
    ) async throws -> V2RuntimeActionResponse {
        try await send(sessionId: sessionId, suffix: "messages", method: .post, body: body)
    }

    func steer(sessionId: V2SessionID, request body: V2RuntimeSteerRequest) async throws -> V2RuntimeActionResponse {
        try await send(sessionId: sessionId, suffix: "steer", method: .post, body: body)
    }

    func interrupt(sessionId: V2SessionID, preserveBackground: Bool) async throws -> V2RuntimeActionResponse {
        let request = HTTPRequest<V2RuntimeInterruptRequest, V2RuntimeActionResponse>(
            method: .post,
            path: runtimePath(sessionId, suffix: "interrupt"),
            body: V2RuntimeInterruptRequest(preserveBackground: preserveBackground)
        )
        return try await transport.send(request)
    }

    /// Stops one SubAgent task (§A3). Mirrors the interrupt call shape: the
    /// server owns the capability gate and the runtime scope, and the RPC
    /// envelope carries the connector's `{stopped: boolean}` result.
    func stopSubagent(sessionId: V2SessionID, taskId: String) async throws -> V2RuntimeActionResponse {
        try await send(sessionId: sessionId, suffix: "subagent/stop", method: .post,
                       body: V2RuntimeStopSubagentRequest(taskId: taskId))
    }

    func notices(sessionId: V2SessionID) async throws -> V2RuntimeNoticeSnapshot {
        try await get(sessionId: sessionId, suffix: "notices", timeout: V2CatchUpReadTimeout.seconds)
    }

    func respondToNotice(
        sessionId: V2SessionID,
        noticeId: V2NoticeID,
        request body: V2RuntimeNoticeRespondRequest
    ) async throws -> V2RuntimeActionResponse {
        let suffix = "notices/\(noticeId.v2URLPathComponentEncoded)/respond"
        return try await send(sessionId: sessionId, suffix: suffix, method: .post, body: body)
    }

    private func get<Response: Decodable>(sessionId: V2SessionID, suffix: String,
                                          timeout: TimeInterval? = nil) async throws -> Response {
        let request = HTTPRequest<EmptyRequestBody, Response>(
            method: .get,
            path: runtimePath(sessionId, suffix: suffix),
            timeout: timeout
        )
        return try await transport.send(request)
    }

    private func send<Body: Encodable, Response: Decodable & Sendable>(
        sessionId: V2SessionID,
        suffix: String,
        method: HTTPMethod,
        body: Body
    ) async throws -> Response {
        let request = HTTPRequest<Body, Response>(
            method: method,
            path: runtimePath(sessionId, suffix: suffix),
            body: body
        )
        return try await transport.send(request)
    }

    private func runtimePath(_ sessionId: V2SessionID, suffix: String) -> String {
        "/sessions/\(sessionId.v2URLPathComponentEncoded)/runtime/\(suffix)"
    }
}
