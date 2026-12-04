import SwiftUI
import Textual

@main
struct AgentsAnywhereApp: App {
    /// Registers the notification delegate before the launch callback returns;
    /// see `AppDelegate` for why a SwiftUI-owned registration is too late.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    /// One photo library read model for the whole scene, like the official
    /// `PhotoLibraryAccess` in `ClaudeScene`; sheets then reuse its cache.
    @State private var recentPhotos = RecentPhotosLoader()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppAppearance.storageKey) private var appearanceValue = AppAppearance.system.rawValue

    init() {
        AppFontRegistry.registerBundledFonts()
        // The shipped queue UI is core's: no pending-send stack above the
        // composer, the offline send key stays disabled with the draft in the
        // composer, queued messages stay in the timeline tail and a paused
        // queue shows SendQueueBanner. The stack is opt-in only.
        UserDefaults.standard.register(defaults: [PendingSendStack.defaultsKey: false])
        // Prism's JSContext is built off the main thread now, not by the
        // first highlighted code block on screen.
        SyntaxHighlighting.prewarm()
        // The official caret instead of the system's thin back chevron.
        NavigationBackIndicator.install()
        // One-time migration of the retired collection-timeline Bool into the
        // render-mode enum, before any view reads the mode.
        TimelineRenderModeSwitch.migrateIfNeeded()
        // Retired cache-limit choices (256 MB, Unlimited) map onto the
        // current menu before any Settings row decodes the stored value.
        LocalCachePolicy.migrateStoredValue()
        // BackgroundTasks requires the launch handler before the app finishes
        // launching (P0 probe; see Background/ContinuedRun.swift).
        ContinuedRun.registerAtLaunch()
        // A frozen screen leaves no trace in the action log: the b1678 hang
        // stopped at a keyboard willHide and went silent for 89 s. The
        // watchdog writes the main-thread stack when the thread stops
        // beating, so the next freeze names its own code.
        MainThreadHangWatchdog.shared.start()
        // Tees stdout so frame windows can name the input SwiftUI says
        // re-ran a shell body (`body.changes`).
        BodyChangeTap.shared.start()
        // Export folders (`tmp/aa-file-*`) are deleted by their owner's
        // deinit, which never runs if the process died with a share sheet
        // up. No export of this process exists yet, so every one found now
        // is a leftover. Off the main thread: it is a directory scan.
        let launchedAt = Date()
        Task.detached(priority: .utility) {
            WorkspaceDownloadedFile.sweepLeftovers(createdBefore: launchedAt)
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains(TimelineAutoRunModel.launchArgument)
                    || ProcessInfo.processInfo.arguments.contains(TimelineAutoRunModel.scrollProfileArgument) {
                    // C3 simulator gate / scroll profiling run; never reachable
                    // from the product UI.
                    TimelineAutoRunRootView()
                } else if ProcessInfo.processInfo.arguments.contains(
                    StackSamplerSelfTest.launchArgument) {
                    // Main-thread stack sampler gate; probe builds only.
                    StackSamplerSelfTestRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitSpikeModel.launchArgument) {
                    // C5/M1 TextKit 2 measurement spike; never reachable from the product UI.
                    TextKitSpikeRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitM3AutoRunModel.launchArgument) {
                    // C5/M3 assistant-body gate; never reachable from the product UI.
                    TextKitM3AutoRunRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitVisualParityAutoRunModel.launchArgument) {
                    // C5 visual-parity capture; never reachable from the product UI.
                    TextKitVisualParityRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitM4BaselineAutoRun.launchArgument) {
                    // C5/M4 streaming baseline probe; never reachable from the product UI.
                    TextKitM4BaselineRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitM4AutoRunModel.launchArgument) {
                    // C5/M4 streaming gate; never reachable from the product UI.
                    TextKitM4AutoRunRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitMaskSpikeAutoRun.launchArgument) {
                    // C5/M4.2 TextKit mask spike; never reachable from the product UI.
                    TextKitMaskSpikeRootView()
                } else if ProcessInfo.processInfo.arguments.contains(TextKitM4_3AutoRunModel.launchArgument) {
                    // C5/M4.3 image/formula/footer gate; never reachable from the product UI.
                    TextKitM4_3AutoRunRootView()
                } else if ProcessInfo.processInfo.arguments.contains(CodeProfileAutoRunModel.launchArgument) {
                    // C5/W8 Code-profile gate; never reachable from the product UI.
                    CodeProfileAutoRunRootView()
                } else if ProcessInfo.processInfo.arguments.contains(AnchorHostProbeModel.launchArgument) {
                    // Safe-area delivery probe; never reachable from the product UI.
                    AnchorHostProbeRootView()
                } else {
                    RootView()
                }
                #else
                RootView()
                #endif
            }
                .environment(appState)
                .environment(recentPhotos)
                .background {
                    #if targetEnvironment(macCatalyst)
                    MacCatalystWindowTitle(appState: appState)
                    #endif
                }
                .preferredColorScheme(appearance.colorScheme)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        appState.setAppInBackground(true)
                        ClientDiagnosticsLog.shared.record(
                            kind: "app.background", dedupe: false)
                    } else if phase == .active {
                        appState.setAppInBackground(false)
                        ClientDiagnosticsLog.shared.record(
                            kind: "app.foreground", dedupe: false)
                    }
                }
        }
    }

    private var appearance: AppAppearance {
        AppAppearance(rawValue: appearanceValue) ?? .system
    }
}
