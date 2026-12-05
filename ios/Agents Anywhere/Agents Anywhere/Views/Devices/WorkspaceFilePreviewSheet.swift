import SwiftUI
import WebKit

/// Every fs-backed preview uses the same scoped Web preview as the Web client.
/// Native code only creates its one-use entry token; file rendering stays in Web.
struct WorkspaceFilePreviewSheet: View {
    let connectorId: String
    let root: String
    let path: String
    let service: V2WorkspaceFilesService
    var session: V2SessionModel?
    var location: SessionFileReference? = nil
    @State private var url: URL?
    @State private var error: String?
    @State private var loading = true
    @State private var attempt = 0
    @State private var downloadedFile: WorkspaceDownloadedFile?
    @State private var isDownloading = false
    @State private var browserRequest = 0
    @State private var isOpeningBrowser = false
    @State private var toasts = ChatToastStore()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private var name: String { (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent }
    private var canRead: Bool {
        guard let session else { return true }
        return session.isValid && session.network.availability != .offline && session.metadata?.connectorStatus == .online
    }
    var body: some View {
        NavigationStack {
            ZStack {
                if let url, error == nil {
                    WorkspacePreviewWebView(url: url, onLoaded: { loading = false }, onFailure: {
                        loading = false; error = $0
                    }, onClose: { dismiss() }, onExternal: { openURL($0) },
                        onDownload: { downloadedFile = $0 }, onDownloadFailure: downloadFailed,
                        onDownloading: { isDownloading = $0 })
                        .id(url)
                }
                if !canRead && url == nil {
                    // With nothing to preview the old bottom strip was the only
                    // child of the stack, so it floated mid-sheet (pp 2026-12-05).
                    // The official offline page is a centred empty state.
                    ZStack {
                        Color(uiColor: .systemBackground)
                        FullScreenEmptyState.offline { attempt += 1 }
                    }
                } else if let error {
                    // A preview that fails is a page-level state, like the
                    // official offline page — not a danger card floating in an
                    // empty sheet (pp 2026-12-05). The page background hides the
                    // failed WebView underneath.
                    ZStack {
                        Color(uiColor: .systemBackground)
                        FullScreenEmptyState(
                            icon: "anthropicon.warning",
                            title: String(localized: "无法预览文件"),
                            message: previewFailureText(error),
                            onRetry: canRead ? { attempt += 1 } : nil)
                    }
                } else if loading { ProgressView(String(localized: "加载预览…")).padding(20).background(.regularMaterial, in: .rect(cornerRadius: 18)) }
            }
            // The Web preview paints its own page background; letting the whole
            // content stack run under the home indicator removes the sheet-
            // coloured strip below the content (pp 2026-11-22). Applied to the
            // stack, not the WebView: the navigation host otherwise keeps the
            // child inside the safe area.
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationTitle(name.isEmpty ? String(localized: "文件预览") : name).navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // Only a preview that is already on screen keeps the old bottom
                // strip; the empty state above owns the whole page otherwise.
                if !canRead, url != nil, error == nil { Text(String(localized: "设备或网络已离线，恢复连接后可重新加载。"))
                    .font(.footnote).foregroundStyle(.secondary).padding(12).frame(maxWidth: .infinity).background(.regularMaterial) }
            }
            .toolbar {
                if isDownloading { ToolbarItem(placement: .topBarLeading) { ProgressView().accessibilityLabel(String(localized: "正在下载")) } }
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "重新加载"), appSymbol: "arrow.clockwise") { attempt += 1 }.disabled(!canRead || loading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isOpeningBrowser {
                        ProgressView().accessibilityLabel(String(localized: "正在打开浏览器"))
                    } else {
                        Button(String(localized: "在浏览器中打开"), appSymbol: "arrow.up.right.square") {
                            guard !isOpeningBrowser else { return }
                            isOpeningBrowser = true; browserRequest += 1
                        }.disabled(!canRead)
                    }
                }
                SheetCloseToolbar { dismiss() }
            }
        }
        .appSheetPresentation(.expanded)
        .overlay(alignment: .top) {
            ChatToastNoticeSlot(store: toasts, isRetrying: false, onRetry: { _ in })
        }
        .sheet(item: $downloadedFile) { file in
            WorkspaceFileActivitySheet(file: file) { error in
                downloadedFile = nil
                if let error { downloadFailed(error) }
            }
        }
        .task(id: "\(attempt):\(canRead)") {
            guard canRead else { loading = false; return }
            // Reload needs a fresh entry token; the previous token may be consumed.
            loading = true; error = nil; url = nil; isDownloading = false
            do {
                let prepared = try await preparePreviewURL()
                try Task.checkCancellation()
                guard canRead else { return }
                url = prepared
            } catch { if !Task.isCancelled { loading = false; self.error = error.localizedDescription } }
        }
        .task(id: browserRequest) {
            guard isOpeningBrowser else { return }
            await openInBrowser()
        }
    }
    /// `HTTPTransport` falls back to Foundation's English status phrase for an
    /// HTTP error, so a 500 would read "internal server error" in the page.
    /// The preview state shows a sentence instead.
    private func previewFailureText(_ message: String) -> String {
        switch message.lowercased() {
        case "internal server error", "bad gateway", "service unavailable", "gateway timeout":
            return String(localized: "服务器暂时不可用，请稍后重试。")
        default:
            return message
        }
    }

    private func preparePreviewURL(embedded: Bool = true) async throws -> URL {
        let entry = V2WorkspaceEntry(name: name, path: path, type: "file", size: nil, modifiedAt: nil)
        return try await service.previewURL(connectorId: connectorId, root: root,
                                            entry: entry, location: location,
                                            embedded: embedded)
    }
    private func openInBrowser() async {
        defer { isOpeningBrowser = false }
        guard canRead else { return }
        toasts.update(source: "browser", failure: nil)
        do {
            // The embedded preview already consumed its token. The browser needs
            // a fresh entry for the same file and source location — without the
            // embedded flag, so Safari keeps the full Web page (pp 2026-11-22).
            let prepared = try await preparePreviewURL(embedded: false)
            try Task.checkCancellation()
            guard canRead else { return }
            let opened = await UIApplication.shared.open(prepared)
            if !opened, !Task.isCancelled {
                browserFailed(String(localized: "无法打开浏览器，请重试。"))
            }
        } catch { if !Task.isCancelled { browserFailed(error.localizedDescription) } }
    }
    private func browserFailed(_ message: String) {
        toasts.update(source: "browser", failure: V2ClientFailure(kind: .rejected, message: message))
    }
    private func downloadFailed(_ message: String) {
        toasts.update(source: "download", failure: V2ClientFailure(kind: .rejected, message: message))
    }
}

private struct WorkspacePreviewWebView: UIViewRepresentable {
    let url: URL
    let onLoaded: () -> Void
    let onFailure: (String) -> Void
    let onClose: () -> Void
    let onExternal: (URL) -> Void
    let onDownload: (WorkspaceDownloadedFile) -> Void
    let onDownloadFailure: (String) -> Void
    let onDownloading: (Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator; webView.uiDelegate = context.coordinator
        webView.isOpaque = false; webView.backgroundColor = .systemBackground
        // WKWebView insets its own scroll view for the bottom safe area: the
        // page stops 34 pt above the screen edge and the scroll view's
        // background shows as a white strip. SwiftUI's ignoresSafeArea cannot
        // reach this inset; turning the automatic adjustment off lets the page
        // paint to the edge (pp 2026-11-22).
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // The preview page is one HTML entry behind a one-use token; a cached
        // copy can predate a Web deploy (the bottom-safe-area fix). Always
        // fetch it fresh.
        webView.load(URLRequest(url: url,
                                cachePolicy: .reloadIgnoringLocalCacheData,
                                timeoutInterval: 60))
        return webView
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.downloads.onComplete = onDownload
        context.coordinator.downloads.onFailure = onDownloadFailure
        context.coordinator.downloads.onLoading = onDownloading
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.downloads.cancel()
        view.stopLoading(); view.navigationDelegate = nil; view.uiDelegate = nil
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: WorkspacePreviewWebView
        let downloads: WorkspacePreviewDownloads
        init(_ parent: WorkspacePreviewWebView) {
            self.parent = parent
            downloads = WorkspacePreviewDownloads(onComplete: parent.onDownload, onFailure: parent.onDownloadFailure, onLoading: parent.onDownloading)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.onLoaded() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { parent.onFailure(String(localized: "预览页面已退出，请重新加载。")) }
        func webViewDidClose(_ webView: WKWebView) { parent.onClose() }
        private func failed(_ error: Error) {
            if (error as? URLError)?.code != .cancelled { parent.onFailure(error.localizedDescription) }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.request.url else { decisionHandler(.cancel); return }
            let scheme = target.scheme?.lowercased() ?? ""
            if ["about", "blob", "data"].contains(scheme) { decisionHandler(action.shouldPerformDownload ? .download : .allow); return }
            guard ["http", "https"].contains(scheme) else { decisionHandler(.cancel); return }
            if target.scheme == parent.url.scheme && target.host == parent.url.host && target.port == parent.url.port {
                decisionHandler(action.shouldPerformDownload ? .download : .allow)
            } else {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated { parent.onExternal(target) }
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(response.canShowMIMEType ? .allow : .download)
        }
        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { downloads.attach(download) }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { downloads.attach(download) }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") { parent.onExternal(url) }
            return nil
        }
    }
}
