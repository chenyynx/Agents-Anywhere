import SwiftUI
import UIKit

/// Preview for one vault file.
///
/// Images get a native zoomable view (downloaded once, kept in a temp file so
/// pinch/pan never re-fetches). PDF, text and markdown keep the shared Web
/// preview every other fs-backed screen uses. Types neither path can show fall
/// back to a clear message plus download/share, instead of a blank WebView.
struct WikiFilePreviewSheet: View {
    let model: WikiModel
    let path: String
    let name: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var downloaded: WorkspaceDownloadedFile?
    @State private var image: UIImage?
    @State private var error: String?
    @State private var loading = false
    @State private var attempt = 0
    @State private var shareFile: WorkspaceDownloadedFile?

    private var kind: WikiFileKind { WikiFileKind(name: name) }

    var body: some View {
        Group {
            switch kind {
            case .image:
                imageSheet
            case .pdf, .text, .markdown:
                webPreview
            case .audio, .video, .archive, .other:
                unsupportedSheet
            }
        }
        .sheet(item: $shareFile) { file in
            WorkspaceFileActivitySheet(file: file) { _ in shareFile = nil }
        }
    }

    // MARK: - Web preview

    @ViewBuilder private var webPreview: some View {
        if let vault = model.current, let service = model.workspaceFiles {
            WorkspaceFilePreviewSheet(
                connectorId: vault.connectorId,
                root: vault.root,
                path: path,
                service: service
            )
        } else {
            unavailableState(String(localized: "登录并连接设备后才能预览。"), retry: nil)
        }
    }

    // MARK: - Images

    private var imageSheet: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                if let image {
                    WikiZoomableImage(image: image)
                        .ignoresSafeArea(edges: .bottom)
                } else if let error {
                    unavailableState(error) {
                        attempt += 1
                    }
                } else {
                    ProgressView(String(localized: "加载预览…"))
                }
            }
            .navigationTitle(name.isEmpty ? String(localized: "文件预览") : name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        shareFile = downloaded
                    } label: {
                        Label(String(localized: "分享"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(downloaded == nil)
                }
            }
        }
        .task(id: attempt) {
            await loadImage()
        }
    }

    private func loadImage() async {
        guard !loading else { return }
        guard model.current != nil else {
            error = String(localized: "登录并连接设备后才能预览。")
            return
        }
        loading = true
        error = nil
        downloaded = nil
        image = nil
        do {
            let file = try await model.download(path: path)
            try Task.checkCancellation()
            guard let decoded = UIImage(contentsOfFile: file.url.path) else {
                throw V2BusinessError.workspaceFilesUnavailable(
                    message: String(localized: "无法解码这张图片。")
                )
            }
            downloaded = file
            image = decoded
        } catch {
            if !Task.isCancelled {
                self.error = WikiFileErrorMapping.message(for: error)
            }
        }
        loading = false
    }

    // MARK: - Unsupported

    private var unsupportedSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer(minLength: 0)
                Image(systemName: kind.symbolName)
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                VStack(spacing: 6) {
                    Text(name)
                        .font(WikiStyle.font(17, weight: .medium))
                        .foregroundStyle(WikiStyle.ink(scheme))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Text("这种文件暂不支持在应用内预览。")
                        .font(WikiStyle.font(13))
                        .foregroundStyle(WikiStyle.secondary(scheme))
                        .multilineTextAlignment(.center)
                }
                if let error {
                    Text(error)
                        .font(WikiStyle.font(12))
                        .foregroundStyle(WikiStyle.rose(scheme))
                        .multilineTextAlignment(.center)
                }
                if loading {
                    ProgressView()
                } else {
                    Button {
                        Task { await downloadForShare() }
                    } label: {
                        Text("下载")
                            .font(WikiStyle.font(14, weight: .medium))
                            .foregroundStyle(WikiStyle.prominentLabel(scheme))
                            .padding(.horizontal, 22)
                            .frame(height: 44)
                            .background(Capsule().fill(WikiStyle.prominentFill(scheme)))
                    }
                    .buttonStyle(WikiPressStyle())
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .navigationTitle(String(localized: "文件预览"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { SheetCloseToolbar { dismiss() } }
        }
    }

    private func downloadForShare() async {
        guard !loading else { return }
        loading = true
        error = nil
        do {
            let file = try await model.download(path: path)
            downloaded = file
            shareFile = file
        } catch {
            self.error = WikiFileErrorMapping.message(for: error)
        }
        loading = false
    }

    // MARK: - States

    private func unavailableState(
        _ message: String,
        retry: (() -> Void)? = nil
    ) -> some View {
        ContentUnavailableView {
            Label(String(localized: "无法预览文件"), systemImage: "doc.badge.ellipsis")
        } description: {
            Text(message)
        } actions: {
            if let retry {
                Button(String(localized: "重试"), action: retry)
            }
        }
        .background(Color(uiColor: .systemBackground))
    }
}

// MARK: - Zoomable image

/// Pinch to zoom (1×–6×), drag when zoomed, double-tap to reset. Kept local so
/// the image surface does not depend on the Web preview page being reachable.
private struct WikiZoomableImage: View {
    let image: UIImage

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private let maxScale: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(magnification)
                .simultaneousGesture(drag)
                .onTapGesture(count: 2) {
                    withAnimation(.snappy(duration: 0.22)) {
                        if scale > 1 {
                            reset()
                        } else {
                            scale = 2
                            lastScale = 2
                        }
                    }
                }
                .accessibilityLabel(String(localized: "图片预览"))
                .accessibilityHint(String(localized: "双指缩放，拖动查看细节。"))
        }
    }

    private var magnification: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .onChanged { value in
                scale = min(max(lastScale * value.magnification, 1), maxScale)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1 { reset() }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { value in
                guard scale > 1 else { return }
                offset = CGSize(
                    width: lastOffset.width + value.translation.width,
                    height: lastOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                guard scale > 1 else {
                    reset()
                    return
                }
                lastOffset = offset
            }
    }

    private func reset() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
    }
}
