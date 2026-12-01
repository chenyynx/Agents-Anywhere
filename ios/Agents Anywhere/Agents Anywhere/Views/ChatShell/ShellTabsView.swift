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
    /// The live tab. This body never reads `selection.tab`: the page slots,
    /// the bar sync and the transition bracket are leaves that do, so a tap
    /// re-runs them and never re-pushes the hosting root.
    let selection: ShellTabSelection
    let chatRoot: ChatRoot
    let onMenu: () -> Void
    /// What `chatRoot` was built from. The parent re-creates this view on
    /// every one of its passes, and `chatRoot`/`onMenu` carry closures that
    /// never compare equal, so each pass re-ran this body and re-pushed the
    /// hosting root (b1897 `body.changes`: two `ChatShellView: @self` passes
    /// per tab switch, one `\ChatSidebarBox.state` pass per drawer commit,
    /// each followed by ShellTabsView + hostSet). Compared by `.equatable()`
    /// at the call site: an unchanged key keeps the hosted tree as it is.
    let renderKey: ShellTabsRenderKey
    @Environment(\.colorScheme) private var colorScheme
    // The pages live in their own hosting controller (see `ShellTabsHost`),
    // which does not inherit the SwiftUI ancestry's environment. Everything
    // the pages read from above this point is re-applied on `pages` below —
    // without it `@Environment(AppState.self)` traps at runtime and the
    // drawer's suspension keys silently fall back to false.
    @Environment(AppState.self) private var appState
    @Environment(RecentPhotosLoader.self) private var recentPhotos: RecentPhotosLoader?
    /// A stable reference set once by the drawer; reading it never re-runs
    /// this body.
    @Environment(\.sidebarDrawerCardDriver) private var cardDriver
    /// The drawer's motion state: a stable reference set once by the drawer,
    /// re-applied to the hosted pages. This body never reads its properties,
    /// so a drawer flip never re-runs it (only the pages' leaf readers).
    @Environment(\.drawerMotion) private var drawerMotion
    // The drawer's presentation environment is NOT read here. Declaring it
    // made every change re-run this body, and every run re-pushes the
    // hosting controller's whole root view (`ShellTabsHost.setContent`).
    // `ShellDrawerEnvironmentMirror` copies it into `drawerMirror` from a
    // leaf view, and `ShellDrawerEnvironmentReapply` re-applies it inside the
    // hosted pages.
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
    /// Lets the selection leaf move the bar on a programmatic tab change
    /// without this body reading the selection.
    @State private var barHandle = ShellTabBarHandle()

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
        .environment(\.drawerMotion, drawerMotion)
    }

    var body: some View {
        let _ = ShellUpdateCounter.bump(.tabsBody)
        let _ = Self._printChanges()
        ShellTabsHost(
            content: pages,
            initialSelection: selection.initialTabUntracked,
            handle: barHandle,
            cardDriver: cardDriver,
            onSelect: select
        )
        .background { ShellDrawerEnvironmentMirror(mirror: drawerMirror) }
        .background { ShellDrawerMotionProbe(motion: drawerMotion) }
        .background {
            ShellTabSelectionObserver(selection: selection, onChange: tabDidChange)
        }
    }

    /// Runs inside the selection leaf, once initially and on every change.
    private func tabDidChange(old: ShellTab, next: ShellTab) {
        barHandle.setSelection?(next)
        // A restored (or programmatic) selection mounts its page too.
        if !visited.contains(next) { visited.insert(next) }
        guard old != next else { return }
        // Brackets the switch so page work can be deferred while it is in
        // flight, and so a transient selection write can be told apart from a
        // settled tab.
        do {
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
                             "to": selection.tab.rawValue],
                    dedupe: false)
            }
        }
    }

    /// One persistent page. Only the selected one is visible; the others stay
    /// mounted at zero opacity (never removed, which is the whole point).
    private func page(_ tab: ShellTab) -> some View {
        ShellPageSlot(tab: tab, selection: selection) {
            pageContent(tab)
        }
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
        guard next != selection.tab else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "shell.tabs.write",
            detail: ["to": next.rawValue],
            dedupe: false)
        TabSwitchProbe.shared.begin(tab: next.rawValue)
        if !visited.contains(next) { visited.insert(next) }
        UIView.performWithoutAnimation {
            withTransaction(Transaction(animation: nil)) {
                selection.tab = next
            }
        }
        TabSwitchProbe.shared.mark("written")
    }
}

extension ShellTabsView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.renderKey == rhs.renderKey
    }
}

/// Every input `ChatShellView.chatTabRoot` reads. The page closures capture
/// only the shell's stable state references, so equal keys build the same
/// pages.
nonisolated struct ShellTabsRenderKey: Equatable, Sendable {
    var panes: ShellPanesModel
    var selection: ObjectIdentifier
    var services: ObjectIdentifier?
    var library: ObjectIdentifier?
    var defaultDevice: String?
    var newSession: UUID
    var chatPane: ObjectIdentifier
}

/// The drawer's presentation for the hosted pages, outside the shell's body.
/// (Motion lives in `DrawerMotionState`, a stable reference passed through.)
@MainActor @Observable
final class ShellDrawerMirror {
    var presentation: SidebarDrawerPresentation = .drawer
}

/// Zero-size leaf that reads the drawer's presentation environment and copies
/// it into the mirror. Being a leaf, its invalidation re-runs only its own
/// body, never the shell's.
private struct ShellDrawerEnvironmentMirror: View {
    let mirror: ShellDrawerMirror
    @Environment(\.sidebarDrawerPresentation) private var presentation

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: presentation, initial: true) { _, value in
                if mirror.presentation != value { mirror.presentation = value }
            }
    }
}

/// Zero-size leaf that opens one `drawer.frame` window per drawer motion.
/// It is the only shell-side reader of the motion state's tracked
/// `isTransitioning`, so a flip re-runs this leaf only.
private struct ShellDrawerMotionProbe: View {
    let motion: DrawerMotionState?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: motion?.isTransitioning ?? false, initial: true) { old, value in
                // The drawer had no frame measurement (b1887 log: three
                // drawer session switches, nothing recorded). One
                // `drawer.frame` window per drawer motion, same fields as
                // `shell.tabs.frame`; tab=open|close is the direction the
                // motion started from.
                if value, !old {
                    TabSwitchProbe.shared.begin(
                        tab: (motion?.currentObscuresDetail ?? false) ? "close" : "open",
                        kind: "drawer.frame")
                }
            }
    }
}

/// Inside the hosting root (which does not inherit the SwiftUI ancestry's
/// environment): re-applies the drawer's presentation to the pages. A mirror
/// change re-runs this body only.
private struct ShellDrawerEnvironmentReapply<Content: View>: View {
    let mirror: ShellDrawerMirror
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .environment(\.sidebarDrawerPresentation, mirror.presentation)
    }
}


/// One persistent page's visibility. Reads the live tab itself, so a switch
/// re-runs the four slots (opacity and two environment keys) inside the
/// hosted tree instead of the shell re-pushing the whole root.
private struct ShellPageSlot<Content: View>: View {
    let tab: ShellTab
    let selection: ShellTabSelection
    @ViewBuilder let content: Content

    var body: some View {
        let visible = selection.tab == tab
        content
            .environment(\.composerFocusEnabled, visible)
            .environment(\.shellTabVisible, visible)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .zIndex(visible ? 1 : 0)
    }
}

/// Zero-size leaf that turns selection changes into the shell's side effects.
private struct ShellTabSelectionObserver: View {
    let selection: ShellTabSelection
    let onChange: (ShellTab, ShellTab) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: selection.tab, initial: true) { old, next in
                onChange(old, next)
            }
    }
}

/// The bar's setter, filled in by the host controller. Not observable: the
/// shell writes through it, nobody reads it in a body.
@MainActor
final class ShellTabBarHandle {
    var setSelection: ((ShellTab) -> Void)?
}
