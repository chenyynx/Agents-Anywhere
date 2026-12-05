import Foundation

struct V2APIClient {
    let serverURL: URL
    let account: V2AccountAPI
    let connectors: V2ConnectorAPI
    let projects: V2ProjectAPI
    let sessions: V2SessionAPI
    let runtime: V2RuntimeAPI
    let attachments: V2AttachmentAPI
    let realtime: V2RealtimeAPI
    /// Shared transport, surfaced for the raw byte routes (attachment images,
    /// workspace transfers) that bypass the JSON envelope.
    let transport: any HTTPTransport
    private let httpTransport: URLSessionHTTPTransport
    private let ownedURLSession: URLSession?

    init(
        serverURL: URL,
        tokenProvider: any AuthTokenProvider,
        urlSession: URLSession? = nil
    ) {
        let session = urlSession ?? URLSession(configuration: V2MobileNetworking.configuration())
        ownedURLSession = urlSession == nil ? session : nil
        self.serverURL = serverURL.normalizedV2ServerURL()
        let transport = URLSessionHTTPTransport(
            serverURL: serverURL,
            urlSession: session,
            tokenProvider: tokenProvider
        )
        self.transport = transport
        httpTransport = transport
        account = V2AccountAPI(transport: transport)
        connectors = V2ConnectorAPI(transport: transport)
        projects = V2ProjectAPI(transport: transport)
        sessions = V2SessionAPI(transport: transport)
        runtime = V2RuntimeAPI(transport: transport)
        attachments = V2AttachmentAPI(transport: transport)
        realtime = V2RealtimeAPI(
            serverURL: serverURL,
            transport: transport,
            webSocketTransport: URLSessionWebSocketTransport(urlSession: session)
        )
    }

    func cancelOutstandingRequests() { ownedURLSession?.invalidateAndCancel() }

    /// See `URLSessionHTTPTransport.resetIdleConnections`.
    func resetIdleConnections() { httpTransport.resetIdleConnections() }
}
