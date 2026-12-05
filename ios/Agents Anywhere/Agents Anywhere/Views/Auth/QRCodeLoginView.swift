import SwiftUI

struct QRCodeLoginView: View {
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var path: [QRLoginRoute] = []
    @State private var isClosing = false
    /// Bumped by 「重新扫码」 and by any pop back toward the scan step, so the
    /// scanner starts over even though the navigation stack keeps its root
    /// view (and the camera's one-shot `didReadCode` flag) alive.
    @State private var scanGeneration = 0

    var onDashboardRequested: () -> Void = {}

    var body: some View {
        NavigationStack(path: $path) {
            QRScanStepView(
                appState: appState,
                onCancel: { dismiss() },
                onPayload: { payload in
                    path.append(.confirm(payload))
                },
            )
            .id(scanGeneration)
            .navigationDestination(for: QRLoginRoute.self) { route in
                switch route {
                case let .confirm(payload):
                    QRConfirmStepView(
                        appState: appState,
                        payload: payload,
                        onCancel: { dismiss() },
                        onWaiting: {
                            path.append(.waiting(payload))
                        },
                    )
                case let .waiting(payload):
                    QRWaitingStepView(
                        appState: appState,
                        payload: payload,
                        onCancel: { dismiss() },
                        onSignedIn: {
                            path.append(.success)
                        },
                        onRescan: {
                            // Emptying the path triggers the rebuild below;
                            // bumping here too would build the scanner twice.
                            path.removeAll()
                        },
                    )
                case .success:
                    AuthResultView(
                        title: String(localized: "Login Success"),
                        message: String(localized: "Your iPhone is signed in. Go to your dashboard to continue."),
                        buttonTitle: String(localized: "Go to Dashboard"),
                        buttonSystemImage: "arrow.right",
                        symbolName: "checkmark.circle.fill",
                        symbolColor: .green,
                        isLoading: isClosing,
                    ) {
                        guard !isClosing else { return }
                        isClosing = true
                        onDashboardRequested()
                    }
                    .navigationBarBackButtonHidden(true)
                }
            }
        }
        // Only when the scanner becomes the top step again (any path back to
        // the root, including 「重新扫码」): the camera's one-shot read flag
        // must start over with it, not eat the next QR code. Popping one
        // level to the confirm step keeps that step's state.
        .onChange(of: path) { previous, next in
            if next.count < previous.count, next.isEmpty { scanGeneration += 1 }
        }
        .appSheetPresentation(.expanded)
    }
}

private enum QRLoginRoute: Hashable {
    case confirm(MobileLoginPayload)
    case waiting(MobileLoginPayload)
    case success
}

private struct QRScanStepView: View {
    let appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    let onCancel: () -> Void
    let onPayload: (MobileLoginPayload) -> Void

    @State private var parseError: String?
    @State private var didReadPayload = false

    var body: some View {
        AuthScreen(
            title: String(localized: "QR Code Login"),
            subtitle: String(localized: "Scan the login QR code from the web console."),
            onCancel: onCancel,
        ) {
            VStack(alignment: .leading, spacing: 16) {
                ZStack(alignment: .bottom) {
                    QRCodeScannerView(
                        onCode: { value in
                            guard !didReadPayload else { return }
                            parsePayload(value)
                        },
                        onError: { message in
                            parseError = message
                        },
                    )
                    .frame(height: 380)
                    .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))

                    Text(String(localized: "Point the camera at the web QR code"))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(AppTheme.glassScrim(colorScheme), in: Capsule())
                        .glassEffect(.regular, in: Capsule())
                        .padding(.bottom, 18)
                }

                if let parseError {
                    Text(parseError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = appState.authError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func parsePayload(_ value: String) {
        parseError = nil
        do {
            let data = Data(value.utf8)
            let decoded = try JSONDecoder().decode(MobileLoginPayload.self, from: data)
            guard decoded.type == "agents-anywhere.mobile-login", decoded.version == 1 else {
                parseError = String(localized: "This is not an Agents Anywhere mobile login QR code.")
                return
            }
            didReadPayload = true
            onPayload(decoded)
        } catch {
            parseError = String(localized: "This QR code is not a valid Agents Anywhere login code.")
        }
    }
}

private struct QRConfirmStepView: View {
    let appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    let payload: MobileLoginPayload
    let onCancel: () -> Void
    let onWaiting: () -> Void

    @State private var isRequesting = false
    @State private var alertMessage: String?
    @State private var requestTask: Task<Void, Never>?

    var body: some View {
        AuthScreen(
            title: String(localized: "Confirm Login"),
            subtitle: String(localized: "Do you want to sign in as \(payload.userId)?"),
            onCancel: onCancel,
        ) {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "Server"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(payload.webUrl)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.groupedFill(colorScheme), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))

                AuthPrimaryButton(
                    title: String(localized: "Log In"),
                    isLoading: isRequesting,
                ) {
                    requestTask = Task { await requestWebConfirmation() }
                }
            }
        }
        .onDisappear { requestTask?.cancel(); requestTask = nil }
        .noticeRouter(.toast, title: String(localized: "Login Request Failed"), message: $alertMessage,
                      dismissTitle: String(localized: "OK"),
                      action: appState.authNeedsLocalNetworkSettings ? .openSettings : nil)
    }

    private func requestWebConfirmation() async {
        guard !isRequesting else { return }
        isRequesting = true
        defer { isRequesting = false }
        if await appState.requestMobileLogin(payload: payload) {
            if !Task.isCancelled { onWaiting() }
        } else if !Task.isCancelled {
            alertMessage = appState.authError ?? String(localized: "The login request could not be started.")
        }
    }
}

private struct QRWaitingStepView: View {
    let appState: AppState
    @Environment(\.colorScheme) private var colorScheme

    let payload: MobileLoginPayload
    let onCancel: () -> Void
    let onSignedIn: () -> Void
    let onRescan: () -> Void

    /// The request reached a terminal state: the waiting screen must not keep
    /// spinning behind an alert. A spent code or a refused request needs a
    /// fresh scan; a poll failure keeps the same request and retries it.
    private enum Terminal: Equatable {
        case expired
        case rejected
        case consumed
        case failed(String)

        var title: String {
            switch self {
            case .expired: String(localized: "二维码已过期")
            case .rejected, .consumed, .failed: String(localized: "Login Request Failed")
            }
        }

        var message: String {
            switch self {
            case .expired: String(localized: "This login request expired. Scan a new QR code.")
            case .rejected: String(localized: "This login request was rejected.")
            case .consumed: String(localized: "This login request has already been used.")
            case .failed(let detail): detail
            }
        }

        var icon: String {
            switch self {
            case .expired: "anthropicon.clock"
            case .rejected, .consumed: "anthropicon.warning"
            case .failed: "anthropicon.cloud"
            }
        }

        var needsRescan: Bool {
            if case .failed = self { return false }
            return true
        }
    }

    @State private var statusText = String(localized: "Waiting for confirmation")
    @State private var isFinishing = false
    @State private var terminal: Terminal?
    @State private var pollingTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let terminal {
                // A page-level terminal state, centered in the navigation
                // content (not inside AuthScreen's ScrollView, which would
                // leave it top-aligned at its intrinsic height).
                FullScreenEmptyState(
                    icon: terminal.icon,
                    title: terminal.title,
                    message: terminal.message,
                    onRetry: {
                        if terminal.needsRescan { onRescan() } else { startPolling() }
                    },
                    retryTitle: terminal.needsRescan
                        ? String(localized: "重新扫码")
                        : String(localized: "重试"))
                    .navigationTitle(String(localized: "QR Code Login"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { SheetCloseToolbar(disabled: isFinishing) { onCancel() } }
            } else {
                AuthScreen(
                    title: String(localized: "Confirm on Web"),
                    subtitle: String(localized: "Click confirm in the web console, then return here."),
                    showsCancel: !isFinishing,
                    onCancel: onCancel,
                ) {
                    VStack(spacing: 24) {
                        AppSymbol("desktopcomputer.and.arrow.down", size: 58)
                            .foregroundStyle(AppTheme.primaryText(colorScheme))

                        Text(statusText)
                            .font(.headline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)

                        ProgressView()
                            .controlSize(.large)
                            .tint(AppTheme.primaryText(colorScheme))
                            .padding(.top, 4)
                    }
                    .padding(.vertical, 24)
                }
            }
        }
        .onAppear {
            if terminal == nil { startPolling() }
        }
        .onDisappear {
            stopPolling()
        }
        // A terminal state is an error surface: one warning per transition,
        // claimed through the shared popup gate.
        .sensoryFeedback(.warning, trigger: terminal) { old, new in
            new != nil && new != old && HapticGate.claimPopupHaptic()
        }
        .navigationBarBackButtonHidden(isFinishing || terminal != nil)
    }

    private func startPolling() {
        stopPolling()
        terminal = nil
        statusText = String(localized: "Waiting for confirmation")
        pollingTask = Task {
            while !Task.isCancelled {
                let shouldContinue = await pollApprovalOnce()
                if !shouldContinue {
                    return
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    @MainActor
    private func pollApprovalOnce() async -> Bool {
        guard let status = await appState.mobileLoginStatus(payload: payload) else {
            terminal = .failed(appState.authError ?? String(localized: "Could not check the login status."))
            return false
        }

        switch status.status {
        case "approved":
            await finishLogin()
            return false
        case "pending_web_confirm":
            statusText = String(localized: "Waiting for confirmation")
            return true
        case "rejected":
            terminal = .rejected
            return false
        case "expired":
            terminal = .expired
            return false
        case "consumed":
            terminal = .consumed
            return false
        default:
            terminal = .failed(String(localized: "Current login status: \(status.status)"))
            return false
        }
    }

    private func finishLogin() async {
        guard !isFinishing else { return }
        isFinishing = true
        await appState.exchangeMobileLogin(payload: payload, showSignedInRoute: false)
        if appState.me != nil {
            onSignedIn()
        } else {
            isFinishing = false
            terminal = .failed(appState.authError ?? String(localized: "The login could not be completed."))
        }
    }
}

#Preview {
    QRCodeLoginView(appState: AppState())
}
