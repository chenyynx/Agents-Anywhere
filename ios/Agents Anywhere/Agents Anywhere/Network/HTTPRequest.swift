import Foundation

nonisolated struct EmptyRequestBody: Encodable {}

nonisolated struct EmptyResponse: Decodable {}

nonisolated struct HTTPUploadFile: Hashable {
    let fieldName: String
    let fileName: String
    let mediaType: String
    let data: Data
    /// Original image pixel dimensions when the caller decoded them. The
    /// multipart body reports them as the `dimensions` form field, aligned to
    /// the files array, so the server can record them without decoding.
    var pixelWidth: Int? = nil
    var pixelHeight: Int? = nil
}

nonisolated struct HTTPUploadRequest<Response: Decodable> {
    let path: String
    let files: [HTTPUploadFile]
    let requiresAuth: Bool

    init(path: String, files: [HTTPUploadFile], requiresAuth: Bool = true) {
        self.path = path
        self.files = files
        self.requiresAuth = requiresAuth
    }
}

nonisolated struct HTTPRequest<Body: Encodable, Response: Decodable> {
    let method: HTTPMethod
    let path: String
    let queryItems: [URLQueryItem]
    let body: Body?
    let requiresAuth: Bool
    /// Per-request timeout (`URLRequest.timeoutInterval`); nil keeps the
    /// session's 30 s. The foreground catch-up reads use a short one: a read
    /// that landed on a connection the network silently dropped while the app
    /// was away waited the full 30 s before its retry (b2036 device log
    /// 2026-12-06 06:12: `timeline.recovery durationMs=32140`, 10 events).
    let timeout: TimeInterval?

    init(
        method: HTTPMethod,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Body? = nil,
        requiresAuth: Bool = true,
        timeout: TimeInterval? = nil
    ) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
        self.body = body
        self.requiresAuth = requiresAuth
        self.timeout = timeout
    }
}

nonisolated extension HTTPRequest where Body == EmptyRequestBody {
    init(
        method: HTTPMethod,
        path: String,
        queryItems: [URLQueryItem] = [],
        requiresAuth: Bool = true,
        timeout: TimeInterval? = nil
    ) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
        self.body = nil
        self.requiresAuth = requiresAuth
        self.timeout = timeout
    }
}
