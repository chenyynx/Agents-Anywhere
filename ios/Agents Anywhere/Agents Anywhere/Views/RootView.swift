import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAccent.storageKey) private var accentValue = AppAccent.storageDefault.rawValue
    @State private var showingManualLogin = false
    @State private var showingQRCodeLogin = false

    var body: some View {
        Group {
            switch appState.route {
            case .loading:
                Color(uiColor: .systemBackground)
            case .signedOut:
                ServiceEntryView(
                    onManualLogin: { showingManualLogin = true },
                    onQRCodeLogin: { showingQRCodeLogin = true },
                )
            case .signedIn:
                // No inputs: a RootView pass must not re-run the shell
                // (b1897: two `ChatShellView: @self changed` per tab switch).
                // Its own state, observation and environment still update it.
                ChatShellView()
                    .equatable()
            }
        }
        .sheet(isPresented: $showingManualLogin) {
            ManualLoginView(appState: appState) {
                appState.activateSignedInRoute()
                showingManualLogin = false
            }
        }
        .sheet(isPresented: $showingQRCodeLogin) {
            QRCodeLoginView(appState: appState) {
                appState.activateSignedInRoute()
                showingQRCodeLogin = false
            }
        }
        .announcementGate(
            server: appState.serverURL,
            route: appState.route,
            blocked: showingManualLogin || showingQRCodeLogin
        )
        .overlay(alignment: .top) {
            if appState.route == .signedIn, let error = appState.restoreConnectionError {
                HStack(spacing: 12) {
                    // Official offline glyph; the same hairline capsule as the
                    // composer's connection notices (pp 2026-12-05).
                    AnthropiconView(name: "anthropicon.cloud", size: .medium)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "暂时无法连接，正在显示本地内容")).font(.footnote.weight(.medium))
                        Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Menu {
                        Button(String(localized: "立即重试"), action: retryServerConnection)
                        Button(String(localized: "返回登录"), action: appState.returnToLogin)
                    } label: { AppSymbol("anthropicon.dotsHorizontal", size: 15).frame(width: 36, height: 36) }
                }
                .pillChrome()
                .padding(.horizontal, 22).padding(.top, 70).frame(maxWidth: 540)
            }
        }
        .tint(AppTheme.accentTextColor(AppAccent.resolve(accentValue), colorScheme))
        .background(AppTheme.appBackground(colorScheme))
    }

    private func retryServerConnection() {
        Task {
            await appState.retryServerConnection()
        }
    }
}

#Preview {
    RootView()
        .environment(AppState())
}
