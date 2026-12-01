import QuartzCore
import SwiftUI
import UIKit

/// The tab shell.
///
/// The old Devices tab was merged into the Chat tab on 2026-11-28: the device
/// page is the Chat tab's list root and a session is pushed above it, so only
/// one session page can ever exist for the Chat tab.
///
/// The pages are **persistent**: every tab that has been opened stays mounted
/// in one stack, and a switch only changes which page is visible. The previous
/// shape hosted them in a SwiftUI `TabView`, whose `UITabBarController`
/// detaches the hidden page; the destination then had to be laid out, drawn
/// and rasterised again on every switch. b1695 measured that cost where it
/// does not live: the main thread idles in the runloop for the whole
/// 200–575 ms freeze while frames stop arriving, and the cost scales with the
/// page's content (chat 575 ms, placeholder tabs 80 ms).
///
/// The bar is a plain `UITabBar` (see `ShellTabBar`), so the Liquid Glass look
/// stays the system's; only page hosting moved out of the controller.
struct ShellTabsView<ChatRoot: View>: View {
    @Binding var panes: ShellPanesModel
    let chatRoot: ChatRoot
    let onMenu: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    // The pages live in their own hosting controller (see `ShellTabsHost`),
    // which does not inherit the SwiftUI ancestry's environment. Everything
    // the pages read from above this point is re-applied on `pages` below —
    // without it `@Environment(AppState.self)` traps at runtime and the
    // drawer's suspension keys silently fall back to false.
    @Environment(AppState.self) private var appState
    @Environment(RecentPhotosLoader.self) private var recentPhotos: RecentPhotosLoader?
    // The drawer's environment is NOT read here. Declaring it made every
    // drawer pan begin/end re-run this body, and every run re-pushes the
    // hosting controller's whole root view (`ShellTabsHost.setContent`).
    // `ShellDrawerEnvironmentMirror` copies it into `drawerMirror` from a
    // leaf view, and `ShellDrawerEnvironmentReapply` re-applies it inside the
    // hosted pages, so only the pages' own readers see the flip.
    @State private var drawerMirror = ShellDrawerMirror()
    @State private var transitionTask: Task<Void, Never>?
    /// True from a tab tap until the switch settles. Pages park data applies
    /// for this window: a timeline refresh landing inside a switch stacked on
    /// it and turned a clean switch into 300–570 ms (b1668 log). A reference
    /// whose flips this body never reads (see `ShellTabTransitionGate`).
    @State private var transitionGate = ShellTabTransitionGate()
    /// Tabs opened at least once. A page is built on its first visit and never
    /// removed afterwards — unmounting is exactly what forces the system to
    /// rasterise it again (see the type comment). This keeps the launch path
    /// lazy: only the restored tab builds at startup.
    @State private var visited: Set<ShellTab> = [.chat]

    /// The legacy detail wrapper tinted the whole page with the primary
    /// control ink. The tab shell must do the same inside each tab, or a
    /// non-default accent recolours the chat's spinners and menus.
    private var contentTint: Color {
        AppTheme.primaryControlBackground(colorScheme)
    }

    /// The four persistent pages. Environment the shell owns is applied here
    /// (inside the value handed to the hosting controller — the hosting root
    /// does not inherit the SwiftUI ancestry's environment).
    private var pages: some View {
        ShellDrawerEnvironmentReapply(mirror: drawerMirror) {
            ZStack {
                ForEach(ShellTab.allCases, id: \.self) { tab in
                    if visited.contains(tab) {
                        page(tab)
                    }
                }
            }
        }
        .environment(appState)
        .environment(recentPhotos)
        .environment(\.shellTabBarActive, true)
        .environment(\.shellTabTransitionGate, transitionGate)
    }

    var body: some View {
        let _ = ShellUpdateCounter.bump(.tabsBody)
        ShellTabsHost(
            content: pages,
            selection: panes.selectedTab,
            onSelect: select
        )
        .background { ShellDrawerEnvironmentMirror(mirror: drawerMirror) }
        .onChange(of: panes.selectedTab, initial: true) { _, next in
            // A restored (or programmatic) selection mounts its page too.
            if !visited.contains(next) { visited.insert(next) }
        }
        // Brackets the switch so page work can be deferred while it is in
        // flight, and so a transient selection write can be told apart from a
        // settled tab.
        .onChange(of: panes.selectedTab) { old, next in
            TabSwitchProbe.shared.mark("onchange", extra: ["from": old.rawValue])
            ClientDiagnosticsLog.shared.record(
                kind: "shell.tabs.transition",
                detail: ["phase": "start",
                         "from": old.rawValue,
                         "to": next.rawValue],
                dedupe: false)
            transitionGate.isActive = true
            transitionTask?.cancel()
            transitionTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                transitionGate.isActive = false
                ClientDiagnosticsLog.shared.record(
                    kind: "shell.tabs.transition",
                    detail: ["phase": "settle",
                             "to": panes.selectedTab.rawValue],
                    dedupe: false)
            }
        }
    }

    /// One persistent page. Only the selected one is visible; the others stay
    /// mounted at zero opacity (never removed, which is the whole point).
    @ViewBuilder private func page(_ tab: ShellTab) -> some View {
        let visible = panes.selectedTab == tab
        pageContent(tab)
            .environment(\.composerFocusEnabled, visible)
            .environment(\.shellTabVisible, visible)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .zIndex(visible ? 1 : 0)
    }

    @ViewBuilder private func pageContent(_ tab: ShellTab) -> some View {
        switch tab {
        case .chat:
            // The shell supplies the whole stack: the device page is the
            // root and a session is pushed above it.
            chatRoot
                .tint(contentTint)
        case .wiki:
            WikiRootView(
                onMenu: onMenu,
                onStartSession: { draft in
                    guard appState.prefillNewSessionDraft(draft) else { return false }
                    panes.startNewChat()
                    return true
                }
            )
            .tint(contentTint)
        case .files:
            NavigationStack {
                PlaceholderTabPage(
                    title: "Files",
                    icon: "anthropicon.files",
                    onMenu: onMenu
                )
            }
        case .artifacts:
            NavigationStack {
                PlaceholderTabPage(
                    title: String(localized: "Artifacts"),
                    icon: "anthropicon.artifacts",
                    onMenu: onMenu
                )
            }
        }
    }

    /// The bar's selection. No system transition runs — the controller that
    /// owned one is gone — so the write is a plain state change; the probe
    /// still brackets it so `shell.tabs.frame` keeps measuring the switch.
    private func select(_ next: ShellTab) {
        guard next != panes.selectedTab else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "shell.tabs.write",
            detail: ["to": next.rawValue],
            dedupe: false)
        TabSwitchProbe.shared.begin(tab: next.rawValue)
        if !visited.contains(next) { visited.insert(next) }
        UIView.performWithoutAnimation {
            withTransaction(Transaction(animation: nil)) {
                panes.selectedTab = next
            }
        }
        TabSwitchProbe.shared.mark("written")
    }
}

/// The drawer's state for the hosted pages, outside the shell's body.
@MainActor @Observable
final class ShellDrawerMirror {
    var presentation: SidebarDrawerPresentation = .drawer
    var obscuresDetail = false
    var isTransitioning = false
}

/// Zero-size leaf that reads the drawer's environment and copies it into the
/// mirror. Being a leaf, its invalidation re-runs only its own body, never the
/// shell's.
private struct ShellDrawerEnvironmentMirror: View {
    let mirror: ShellDrawerMirror
    @Environment(\.sidebarDrawerPresentation) private var presentation
    @Environment(\.sidebarDrawerObscuresDetail) private var obscuresDetail
    @Environment(\.sidebarDrawerIsTransitioning) private var isTransitioning

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: presentation, initial: true) { _, value in
                if mirror.presentation != value { mirror.presentation = value }
            }
            .onChange(of: obscuresDetail, initial: true) { _, value in
                if mirror.obscuresDetail != value { mirror.obscuresDetail = value }
            }
            .onChange(of: isTransitioning, initial: true) { _, value in
                if mirror.isTransitioning != value { mirror.isTransitioning = value }
            }
    }
}

/// Inside the hosting root (which does not inherit the SwiftUI ancestry's
/// environment): re-applies the drawer's values to the pages. A mirror change
/// re-runs this body only; the pages' unchanged inputs are diffed away and
/// only the views that read the drawer keys update.
private struct ShellDrawerEnvironmentReapply<Content: View>: View {
    let mirror: ShellDrawerMirror
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.sidebarDrawerPresentation, mirror.presentation)
            .environment(\.sidebarDrawerObscuresDetail, mirror.obscuresDetail)
            .environment(\.sidebarDrawerIsTransitioning, mirror.isTransitioning)
    }
}
