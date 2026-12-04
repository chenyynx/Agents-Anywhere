import SwiftUI
import UIKit

struct ChatShellView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The tab page's visibility; the root conversation also needs it off
    /// while the list or a pushed page covers it.
    @Environment(\.shellTabVisible) private var shellTabVisible

    /// Drawer state lives in an observable box: a `@State` struct re-ran
    /// this whole body (and re-pushed the tab pages' hosting root) on every
    /// drawer open/close (b1889: shellBody 1–2, hostSet 1–2 per motion,
    /// `shell.body.cause sidebar`). Only the drawer's binding and the
    /// visibility leaf read it now.
    @State private var sidebarBox = ChatSidebarBox()
    private var sidebar: ChatSidebarState {
        get { sidebarBox.state }
        nonmutating set { sidebarBox.state = newValue }
    }
    @State private var newSessionPresentationID = UUID()
    @State private var panes = ShellPanesModel()
    /// The live tab. Kept out of `panes` so a bar tap does not invalidate
    /// this body (see `ShellPanesModel.chatRequest`). Only leaf views read
    /// `tabSelection.tab`; this body only hands the reference down.
    @State private var tabSelection = ShellTabSelection()
    /// Names the input that re-ran this body: `shell.body.cause`, one line a
    /// second whenever it re-ran at all (b1888 still showed shellBody=2 per
    /// tab switch after the selection left `panes`).
    @State private var shellCauseProbe = TimelineBodyCauseProbe(kind: "shell.body.cause", minPasses: 1)
    @State private var panesScope: V2ClientScope?
    /// The scope whose launch preference was already applied; a size-class
    /// re-entry with the same scope must not re-apply it.
    @State private var startPageScope: V2ClientScope?
    /// Pairing entry shared by the drawer and the list root.
    @State private var showsPairing = false
    /// Owns the chat tab's session model outside the tab page, like the
    /// official SessionRegistry keeps the store alive across tab switches.
    @State private var chatPane = ChatPaneStore()
    /// The tab-shell switch. Not `@AppStorage`: that re-ran this body on every
    /// tab switch with the value unchanged (see `ShellTabSettings`).
    private var shellTabsEnabled: Bool { ShellTabSettings.shared.tabsEnabled }

    private var selection: ChatShellSelection {
        get { appState.chatSelection }
        nonmutating set { appState.chatSelection = newValue }
    }

    /// The tab shell replaces the phone drawer only. iPad keeps the native
    /// split layout until the two-column design is scoped.
    private var tabShellActive: Bool {
        shellTabsEnabled && horizontalSizeClass != .regular
    }

    var body: some View {
        let bodyStartedAt = CACurrentMediaTime()
        let _ = ShellUpdateCounter.bump(.shellBody)
        let _ = Self._printChanges()
        let _ = shellCauseProbe.note(sessionID: nil, visible: true, inputs: shellCauseInputs)
        let content = shellBody()
        let _ = noteBodyBuild(startedAt: bodyStartedAt)
        content
    }

    /// The body-cause probe's inputs: only what this body already reads
    /// (b1894: the probe's own reads of `appState.sessions` and friends
    /// subscribed the shell — and the tab pages' hosting root — to every
    /// session-list update while streaming). Separate statements: one array
    /// literal times out the type checker.
    private func shellCauseInputs() -> [(String, Int)] {
        var inputs: [(String, Int)] = []
        inputs.append(("panes", panes.chatRequest &+ panes.listPath.count &* 31
                    &+ String(describing: panes.chatMode).hashValue &+ (panes.chatDevice?.hashValue ?? 0)))
        inputs.append(("selection", String(describing: appState.chatSelection).hashValue))
        inputs.append(("services", appState.nativeChatServices.map { ObjectIdentifier($0).hashValue } ?? 0))
        inputs.append(("me", appState.me?.userId.hashValue ?? 0))
        inputs.append(("tabVisible", shellTabVisible ? 1 : 0))
        inputs.append(("scene", scenePhase.hashValue))
        inputs.append(("size", horizontalSizeClass.hashValue))
        inputs.append(("pairing", showsPairing ? 1 : 0))
        inputs.append(("newSession", newSessionPresentationID.hashValue))
        inputs.append(("scope", panesScope.map { String(describing: $0).hashValue } ?? 0))
        inputs.append(("sidebar", sidebarBox.untrackedIsOpen ? 1 : 0))
        return inputs
    }

    /// Times the shell's view-tree construction. Every `panes` write
    /// re-evaluates this body, so a slow build here would put a tab switch's
    /// stall on our side of the line instead of on the bar's transition.
    private func noteBodyBuild(startedAt: CFTimeInterval) {
        let ms = (CACurrentMediaTime() - startedAt) * 1000
        guard ms >= 10 else { return }
        ClientDiagnosticsLog.shared.record(
            kind: "shell.body.build",
            detail: ["ms": String(format: "%.1f", ms)],
            dedupe: false)
    }

    @ViewBuilder private func shellBody() -> some View {
        // NavigationSplitView adapts to a single stack in a compact system size
        // class. Use that same system trait for the drawer fallback, never a
        // device model, screen measurement or custom window-width breakpoint.
        let layout = ChatSidebarState.Layout.resolve(
            hasRegularWidth: horizontalSizeClass == .regular
        )
        Group {
            if tabShellActive {
                tabShell(layout)
            } else {
                legacyShell(layout)
            }
        }
        .onChange(of: layout, initial: true) { _, next in sidebar.setLayout(next) }
        .onChange(of: tabShellActive, initial: true) { _, active in
            if active {
                // A size-class return re-enters the tab shell with the same
                // client scope; the saved panes may have gone stale while the
                // legacy shell owned the selection, so force the reload.
                panesScope = nil
                loadPanes(appState.clientScope)
            } else {
                chatPane.retain(legacyChatSessionIDs(appState.chatSelection))
            }
        }
        .onChange(of: appState.clientScope, initial: true) { _, scope in
            loadPanes(scope)
        }
        .onChange(of: appState.chatSelection) { _, next in
            // The pane cache follows `panes`: syncing the Chat root below
            // releases models that are neither the root nor on the device
            // stack.
            syncPanesFromSelection(next)
            if !tabShellActive {
                // The legacy shell has no `panes`; only the selected session
                // stays alive, exactly like the old view-owned model.
                chatPane.retain(legacyChatSessionIDs(next))
            }
        }
        .onChange(of: panes) { _, next in
            recordPanes(next, reason: "change")
            chatPane.retain(liveChatSessionIDs(next))
            persistPanes(next)
        }
        // Every navigation intent that lands on Chat bumps `chatRequest`.
        .onChange(of: panes.chatRequest) { _, _ in
            if tabSelection.tab != .chat { tabSelection.tab = .chat }
        }
        // Warm the next draft even when launch restores a session/device.
        // Remounting the welcome view no longer starts its first data load.
        // A leaf owns the task: its id reads `NewSessionModel.refreshKey`
        // (connectors, online state, network), and reading it here re-ran this
        // body on every connector refresh (b1905: `\NewSessionModel.connectors
        // changed` inside 151–170 ms scroll frames).
        .background {
            NewSessionWarmup(
                model: appState.nativeChatServices?.newSession,
                presentationID: newSessionPresentationID,
                connectors: { [appState] in appState.connectors })
        }
        .alert(String(localized: "Could not update session"), isPresented: sessionActionErrorBinding) {
            Button(String(localized: "OK"), role: .cancel) {
                appState.dismissSessionActionError()
            }
        } message: {
            Text(appState.sessionActionError ?? "")
        }
        .sheet(item: agentSetupBinding) { connector in
            if let services = appState.nativeChatServices {
                AgentSetupSheet(connector: connector, model: services.agents(on: connector.id)) {
                    services.agentSetup.finish(connector.id)
                    Task { await appState.refreshDashboard() }
                }
            }
        }
        // A second `.sheet` on the same view chain can shadow the agent-setup
        // sheet; host this one on a zero-size background like the composer's
        // pickers.
        .background {
            Color.clear
                .sheet(isPresented: $showsPairing, onDismiss: {
                    appState.nativeChatServices?.agentSetup.pairingFormPresented = false
                }) {
                    PairDeviceSheet()
                }
        }
        // The visible/watched session depends on the live tab; a leaf reads
        // it so a tab tap re-runs the leaf, not this body.
        .background {
            ShellSessionVisibilitySync(
                selection: tabSelection,
                panes: panes,
                sidebar: sidebarBox,
                sceneActive: scenePhase == .active,
                tabShellActive: tabShellActive,
                legacySessionID: selectedSessionId,
                onVisible: { appState.setVisibleSession($0) },
                onWatched: { appState.setWatchedSession($0) },
                onTabChanged: tabDidChange)
        }
        .onDisappear {
            appState.setVisibleSession(nil)
            appState.setWatchedSession(nil)
        }
    }

    // MARK: - Shells

    private func tabShell(_ layout: ChatSidebarState.Layout) -> some View {
        ChatTabDrawer(sidebar: sidebarBox) { _ in
            ChatSidebarHeaderView()
        } sidebarContent: { safeAreaInsets in
            sidebarContent(safeAreaInsets: safeAreaInsets)
        } content: { _ in
            ShellTabsView(
                panes: $panes,
                selection: tabSelection,
                chatRoot: chatTabRoot,
                onMenu: toggleSidebar,
                renderKey: tabsRenderKey
            )
            .equatable()
        }
    }

    private func legacyShell(_ layout: ChatSidebarState.Layout) -> some View {
        SidebarDrawer(
            isOpen: sidebarBinding(for: layout),
            presentation: layout == .regularSplit ? .nativeSidebar : .drawer,
            configuration: .chat
        ) { _ in
            ChatSidebarHeaderView()
        } sidebar: { safeAreaInsets in
            sidebarContent(safeAreaInsets: safeAreaInsets)
        } content: { _ in
            mainContent
                .modifier(ChatDetailNavigation())
        }
    }

    private func sidebarContent(safeAreaInsets: EdgeInsets) -> some View {
        let services = appState.nativeChatServices
        return ChatSidebarView(
            appState: appState,
            agentSetup: services?.agentSetup,
            safeAreaInsets: safeAreaInsets,
            library: appState.activeDashboardLibrary,
            // The merged tab's list mode is the device page; the drawer
            // keeps no second device section. One entry ("查看全部") is the
            // way to the list, and the iPad/legacy shell still owns its own.
            showsDevicesSection: !tabShellActive,
            repository: services?.dashboardRepository,
            onNewProjectSession: startProjectSession,
            onRestoreSession: { await appState.setSessionArchived(sessionId: $0, archived: false) },
            account: sidebarAccount,
            devicesTabActive: tabShellActive,
            devicesTabDeviceId: tabShellActive ? panes.chatDevice : nil,
            showsViewAll: tabShellActive,
            onShowAll: showList,
            legacyDeviceId: {
                if case let .device(id) = selection { return id }
                return nil
            }(),
            selectedSessionId: selectedSessionId,
            isLoadingDevices: appState.isDashboardLoading && !appState.hasLoadedConnectors,
            isLoadingSessions: appState.isDashboardLoading && !appState.hasLoadedSessions,
            onNewSession: startNewSession,
            onOpenDevice: openDevice,
            onOpenSession: openSession,
            onRenameSession: renameSession,
            onToggleSessionPinned: setSessionPinned,
            onArchiveSession: archiveSession,
            onCopyDeviceId: copyDeviceId,
            onCopySessionId: copySessionId
        )
    }

    // MARK: - Tab roots

    /// Two peer modes. `查看全部` switches to the list in place (only the
    /// drawer's close animates); the list's own rows push sessions/compose
    /// with the system back button.
    private var chatTabRoot: some View {
        Group {
            switch panes.chatMode {
            case .list:
                NavigationStack(path: $panes.listPath) {
                    Group {
                        if let services = appState.nativeChatServices {
                            DevicePageHost(
                                appState: appState, library: appState.activeDashboardLibrary,
                                connectorId: panes.chatDevice ?? defaultDeviceID,
                                showsMenuButton: true,
                                onMenu: toggleSidebar,
                                onOpenDevice: openDevice,
                                onCopyDeviceId: copyDeviceId,
                                onOpenSession: pushChatSession,
                                onPair: startPairing,
                                onNewSession: { path in
                                    if let id = panes.chatDevice ?? defaultDeviceID {
                                        services.newSession.focusDevice(id, workspace: path)
                                    }
                                    pushNewChat(workspace: path)
                                },
                                onNewProjectSession: startProjectSessionFromList,
                                onConnectorUpdated: appState.updateConnector,
                                onConnectorDeleted: removeConnector,
                                onSessionsUpdated: appState.updateSessions,
                                onSetSessionsArchived: appState.setSessionsArchived)
                        } else {
                            shellPlaceholderPage()
                        }
                    }
                    // Registered outside the services branch: a restored
                    // `listPath` must always find its destinations.
                    .navigationDestination(for: ChatTabRoute.self) { route in
                        if let services = appState.nativeChatServices {
                            switch route {
                            case let .session(id):
                                SessionPageHost(
                                    appState: appState, services: services, chatPane: chatPane,
                                    library: appState.activeDashboardLibrary, sessionID: id,
                                    paneRole: .chat, showsMenuButton: false,
                                    onMenu: toggleSidebar,
                                    onTogglePinned: { pinned in
                                        setSessionPinned(id, pinned: pinned)
                                    })
                            case .newSession:
                                NewSessionPageHost(
                                    appState: appState, services: services,
                                    library: appState.activeDashboardLibrary,
                                    onMenu: toggleSidebar, showsMenuButton: false,
                                    onOpenDevice: openDevice,
                                    onCreated: { session in
                                        appState.updateSession(session)
                                        panes.finishNewChat(session.id)
                                        selection = .session(session.id)
                                    },
                                    onRefresh: { await appState.refreshDashboard(); return appState.connectors })
                            }
                        } else {
                            shellPlaceholderPage()
                        }
                    }
                }
                .ignoresSafeArea(.keyboard)
            case let .conversation(root):
                NavigationStack {
                    Group {
                        switch root {
                        case let .session(id):
                            if let services = appState.nativeChatServices {
                                SessionPageHost(
                                    appState: appState, services: services, chatPane: chatPane,
                                    library: appState.activeDashboardLibrary, sessionID: id,
                                    paneRole: .chat, showsMenuButton: true,
                                    onMenu: toggleSidebar,
                                    onTogglePinned: { pinned in
                                        setSessionPinned(id, pinned: pinned)
                                    })
                            } else {
                                shellPlaceholderPage()
                            }
                        case .newSession:
                            if let services = appState.nativeChatServices {
                                NewSessionPageHost(
                                    appState: appState, services: services,
                                    library: appState.activeDashboardLibrary,
                                    onMenu: toggleSidebar, onOpenDevice: openDevice,
                                    onCreated: { session in
                                        appState.updateSession(session)
                                        panes.openChatSession(session.id)
                                        selection = .session(session.id)
                                    },
                                    onRefresh: { await appState.refreshDashboard(); return appState.connectors })
                                    .id(newSessionPresentationID)
                            } else {
                                shellPlaceholderPage()
                            }
                        }
                    }
                }
                .ignoresSafeArea(.keyboard)
            }
        }
    }

    private var tabsRenderKey: ShellTabsRenderKey {
        ShellTabsRenderKey(
            panes: panes,
            selection: ObjectIdentifier(tabSelection),
            services: appState.nativeChatServices.map { ObjectIdentifier($0) },
            library: appState.activeDashboardLibrary.map { ObjectIdentifier($0) },
            defaultDevice: defaultDeviceID.map { String(describing: $0) },
            newSession: newSessionPresentationID,
            chatPane: ObjectIdentifier(chatPane))
    }

    /// Fallback device for the tab root: first online, else first.
    private var defaultDeviceID: V2ConnectorID? {
        appState.connectors.first { $0.status == .online }?.id
            ?? appState.connectors.first?.id
    }

    @ViewBuilder private var mainContent: some View {
        if case let .device(connectorId) = selection {
            DevicePageHost(
                appState: appState, library: appState.activeDashboardLibrary,
                connectorId: connectorId, showsMenuButton: true,
                onMenu: toggleSidebar, onOpenDevice: openDevice,
                onCopyDeviceId: copyDeviceId, onOpenSession: openSession,
                onPair: startPairing,
                onNewSession: { path in
                    if let model = appState.nativeChatServices?.newSession {
                        model.focusDevice(connectorId, workspace: path)
                    }
                    startNewSession()
                },
                onNewProjectSession: startProjectSession,
                onConnectorUpdated: appState.updateConnector,
                onConnectorDeleted: removeConnector,
                onSessionsUpdated: appState.updateSessions,
                onSetSessionsArchived: appState.setSessionsArchived)
        } else if let services = appState.nativeChatServices {
            if case let .session(id) = selection {
                SessionPageHost(
                    appState: appState, services: services, chatPane: chatPane,
                    library: appState.activeDashboardLibrary, sessionID: id,
                    paneRole: .chat, showsMenuButton: true,
                    onMenu: toggleSidebar,
                    onTogglePinned: { pinned in setSessionPinned(id, pinned: pinned) })
            } else {
                NewSessionPageHost(
                    appState: appState, services: services,
                    library: appState.activeDashboardLibrary,
                    onMenu: toggleSidebar, onOpenDevice: openDevice,
                    onCreated: { session in
                        appState.updateSession(session)
                        if selection == .newSession { openSession(session.id) }
                    },
                    onRefresh: { await appState.refreshDashboard(); return appState.connectors })
                    .id(newSessionPresentationID)
            }
        } else {
            shellPlaceholderPage()
        }
    }

    /// Pushed pages leave the leading bar slot to the system back button; the
    /// root keeps the drawer hamburger.
    private func shellPlaceholderPage(showsMenuButton: Bool = true) -> some View {
        ChatShellPlaceholderPage(
            isConnecting: appState.isRetryingServerConnection,
            title: selectedContentTitle ?? "",
            onOpenSidebar: openSidebar,
            showsMenuButton: showsMenuButton
        )
    }

    // MARK: - Sidebar inputs

    private func sidebarBinding(for layout: ChatSidebarState.Layout) -> Binding<Bool> {
        Binding(get: { sidebar.isOpen(in: layout) }, set: { isOpen in
            sidebar.setLayout(layout)
            sidebar.isOpen = isOpen
        })
    }

    private var selectedSessionId: V2SessionID? {
        if tabShellActive {
            return panes.visibleSessionId(obscured: false)
        }
        guard case let .session(id) = selection else { return nil }
        return id
    }

    private var selectedContentTitle: String? {
        switch selection {
        case .newSession:
            return nil
        case let .device(id):
            return appState.connectors.first { $0.id == id }?.name
        case let .session(id):
            return appState.sessions.first { $0.id == id }?.title
        }
    }

    private var sessionActionErrorBinding: Binding<Bool> {
        Binding(
            get: { appState.sessionActionError != nil },
            set: { isPresented in
                if !isPresented {
                    appState.dismissSessionActionError()
                }
            }
        )
    }

    private var agentSetupBinding: Binding<V2Connector?> {
        Binding(get: { appState.nativeChatServices?.agentSetup.presentedConnector }, set: { value in
            if value == nil, let setup = appState.nativeChatServices?.agentSetup, let connector = setup.presentedConnector {
                setup.finish(connector.id)
            }
        })
    }

    private var sidebarAccount: ChatSidebarAccount? {
        guard let me = appState.me else { return nil }
        return ChatSidebarAccount(me: me, avatarSource: appState.accountAvatarSource)
    }

    // MARK: - Pane state

    private func loadPanes(_ scope: V2ClientScope?) {
        guard tabShellActive, let scope, panesScope != scope else { return }
        // The pane snapshot is the tab shell's truth; the legacy selection is
        // only a fallback when no snapshot exists (the store seeds from it).
        // Re-adopting it here would turn a restored list into the last session.
        var loaded = appState.shellPanes(in: scope)
        if startPageScope != scope {
            loaded.applyStartPage(ShellStartPage.current())
            startPageScope = scope
        }
        // `panes.selectedTab` stays `.chat` from here on: the live tab is
        // `tabSelection`, and `panes.visibleSessionId` then always answers
        // "the Chat tab's session" (the leaf applies the live tab).
        if tabSelection.tab != loaded.selectedTab { tabSelection.tab = loaded.selectedTab }
        loaded.selectedTab = .chat
        panes = loaded
        panesScope = scope
    }

    private func syncPanesFromSelection(_ next: ChatShellSelection) {
        guard tabShellActive else { return }
        switch next {
        case .newSession:
            // Deleting a device/archiving a session writes `.newSession`:
            // reset a conversation compose target and pop a pushed list
            // session back to the list root.
            switch panes.chatMode {
            case let .conversation(root):
                if case .session = root { panes.chatMode = .conversation(.newSession(workspace: nil)) }
            case .list:
                if case .session? = panes.listPath.last { panes.listPath.removeLast() }
            }
        case let .session(id):
            if panes.visibleSessionId(obscured: false) != id {
                panes.openChatSession(id)
            } else if tabSelection.tab != .chat {
                panes.requestChat()
            }
        case let .device(id):
            if panes.chatDevice != id || !panes.isListMode {
                panes.openDevice(id)
            }
        }
    }

    private func persistPanes(_ next: ShellPanesModel) {
        guard tabShellActive, let scope = panesScope else { return }
        var saved = next
        saved.selectedTab = tabSelection.tab
        appState.saveShellPanes(saved, in: scope)
    }

    /// A tab change from the bar or an intent. Persists and logs without
    /// writing `panes` (a write would re-run this body).
    private func tabDidChange(_ tab: ShellTab) {
        guard tabShellActive else { return }
        persistPanes(panes)
        recordPanes(panes, reason: "change")
    }

    /// The pages that may keep a live pane: the Chat tab root and the Device
    /// stack's session. Everything else is released with its observer.
    /// One state line per pane change: tab, Chat root, root device and the
    /// session drill-down. Enough to reconstruct a navigation bug without a
    /// verbal description.
    private func recordPanes(_ next: ShellPanesModel, reason: String) {
        let mode: String
        let root: String
        switch next.chatMode {
        case .list:
            mode = "list"
            root = ""
        case let .conversation(value):
            mode = "chat"
            switch value {
            case let .session(id): root = id
            case .newSession: root = "new"
            }
        }
        let path = next.listPath.map { route -> String in
            switch route {
            case let .session(id): return "s:\(id)"
            case .newSession: return "new"
            }
        }.joined(separator: ">")
        ClientDiagnosticsLog.shared.record(
            kind: "shell.tabs.state",
            detail: ["reason": reason,
                     "tab": tabSelection.tab.rawValue,
                     "device": next.chatDevice ?? "auto",
                     "mode": mode,
                     "root": root,
                     "path": path,
                     "last": next.lastSessionID ?? "",
                     "visible": next.withTab(tabSelection.tab).visibleSessionId(obscured: false) ?? ""],
            dedupe: true)
    }

    private func liveChatSessionIDs(_ panes: ShellPanesModel) -> Set<V2SessionID> {
        var ids: Set<V2SessionID> = []
        if case let .conversation(root) = panes.chatMode, case let .session(id) = root {
            ids.insert(id)
        }
        for route in panes.listPath {
            if case let .session(id) = route { ids.insert(id) }
        }
        return ids
    }

    /// The legacy shell has no pane cache: its only live session is the one
    /// the selection shows.
    private func legacyChatSessionIDs(_ selection: ChatShellSelection) -> Set<V2SessionID> {
        if case let .session(id) = selection { return [id] }
        return []
    }

    // MARK: - Navigation actions

    private func startProjectSession(_ id: String) {
        guard let services = appState.nativeChatServices else { return }
        services.newSession.updateProjects(services.dashboardRepository.projects)
        guard services.newSession.selectProject(id) else { return }
        startNewSession()
    }

    private func startNewSession() {
        // Reselecting this destination must also remount its local presentation
        // state, including the welcome reveal. The account still owns the draft.
        newSessionPresentationID = UUID()
        if tabShellActive {
            panes.startNewChat()
        }
        selection = .newSession
        sidebar.selectDestination()
    }

    /// A project row inside the pushed list: the compose page is a push above
    /// the list, while the sidebar's project rows replace the root.
    private func startProjectSessionFromList(_ id: String) {
        guard let services = appState.nativeChatServices else { return }
        services.newSession.updateProjects(services.dashboardRepository.projects)
        guard services.newSession.selectProject(id) else { return }
        pushNewChat(workspace: nil)
    }

    private func openDevice(_ id: V2ConnectorID) {
        if tabShellActive {
            ClientDiagnosticsLog.shared.record(
                kind: "device.tab.open",
                detail: ["device": id, "previous": panes.chatDevice ?? "auto"])
            panes.openDevice(id)
        } else {
            selection = .device(id)
        }
        sidebar.selectDestination()
    }

    private func openSession(_ id: V2SessionID) {
        // b1923: the page this tap mounts defers its transcript off the tap frame.
        SessionOpenDeferral.noteDrawerOpen(id)
        if tabShellActive {
            panes.openChatSession(id)
        }
        selection = .session(id)
        sidebar.selectDestination()
    }

    /// A list row's session: push it above the list.
    private func pushChatSession(_ id: V2SessionID) {
        panes.pushChatSession(id)
        selection = .session(id)
        sidebar.selectDestination()
    }

    /// A list row's compose page: push it above the list.
    private func pushNewChat(workspace: String?) {
        panes.pushNewChat(workspace: workspace)
        sidebar.selectDestination()
    }

    /// The sidebar's "查看全部" entry: switch to the list mode in place.
    /// Only the drawer's close animates; no second NavigationStack push.
    private func showList() {
        if tabShellActive {
            panes.showList()
        } else if let id = panes.chatDevice ?? defaultDeviceID {
            selection = .device(id)
        }
        sidebar.selectDestination()
    }

    private func removeConnector(_ id: V2ConnectorID) {
        // Resolve before the removal drops the connector's sessions from
        // `appState.sessions`.
        var clearsRoot = false
        if case let .conversation(root) = panes.chatMode, case let .session(rootID) = root {
            clearsRoot = appState.sessions.first { $0.id == rootID }?.connectorId == id
        }
        var clearsPushed = false
        if case .list = panes.chatMode, case let .session(pushedID)? = panes.listPath.last {
            clearsPushed = appState.sessions.first { $0.id == pushedID }?.connectorId == id
        }
        let clearsLast: Bool = {
            guard let last = panes.lastSessionID else { return false }
            return appState.sessions.first { $0.id == last }?.connectorId == id
        }()
        ClientDiagnosticsLog.shared.record(
            kind: "device.tab.delete",
            detail: ["device": id,
                     "root": panes.chatDevice == id ? "1" : "0",
                     "visible": (clearsRoot || clearsPushed) ? "1" : "0"])
        appState.removeConnector(connectorId: id)
        if tabShellActive {
            if panes.chatDevice == id { panes.chatDevice = nil }
            if clearsLast { panes.lastSessionID = nil }
            if clearsPushed {
                panes.listPath = []
                panes.lastSessionID = nil
            }
            if clearsRoot {
                panes.chatMode = .conversation(.newSession(workspace: nil))
                panes.lastSessionID = nil
                // The Chat tab's visible page is gone; reset the cross-shell
                // pointer with it. Unrelated state is left alone.
                selection = .newSession
            }
        } else {
            selection = .newSession
        }
    }

    private func renameSession(_ id: V2SessionID, title: String) {
        Task {
            _ = await appState.renameSession(sessionId: id, title: title)
        }
    }

    private func setSessionPinned(_ id: V2SessionID, pinned: Bool) {
        Task {
            _ = await appState.setSessionPinned(sessionId: id, pinned: pinned)
        }
    }

    private func archiveSession(_ id: V2SessionID) {
        Task {
            let shouldArchive = appState.sessions.first { $0.id == id }?.archived != true
            let changed = await appState.setSessionArchived(sessionId: id, archived: shouldArchive)
            guard changed, shouldArchive else { return }
            if tabShellActive {
                // The archived session may be the visible page (the top of
                // the Chat stack). Pop it back to the list and stay on the
                // tab the user is already on.
                if panes.lastSessionID == id { panes.lastSessionID = nil }
                if case .list = panes.chatMode,
                   case let .session(topID)? = panes.listPath.last, topID == id {
                    panes.listPath.removeLast()
                    selection = .newSession
                } else if case let .conversation(root) = panes.chatMode,
                          case let .session(rootID) = root, rootID == id {
                    panes.chatMode = .conversation(.newSession(workspace: nil))
                    selection = .newSession
                }
            } else if selectedSessionId == id {
                selection = .newSession
            }
        }
    }

    private func copyDeviceId(_ id: V2ConnectorID) {
        UIPasteboard.general.string = id
    }

    private func copySessionId(_ id: V2SessionID) {
        UIPasteboard.general.string = id
    }

    private func startPairing() {
        ClientDiagnosticsLog.shared.record(kind: "device.pair.open")
        appState.nativeChatServices?.agentSetup.pairingFormPresented = true
        showsPairing = true
    }

    private func toggleSidebar() {
        sidebar.isOpen.toggle()
    }

    private func openSidebar() {
        sidebar.isOpen = true
    }
}

/// Zero-size leaf owning the new-session warm-up task, so only it subscribes
/// to `NewSessionModel.refreshKey`.
private struct NewSessionWarmup: View {
    let model: NewSessionModel?
    let presentationID: UUID
    let connectors: () -> [V2Connector]

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: NewSessionLoadKey(target: model?.refreshKey, presentationID: presentationID)) {
                guard let model else { return }
                await model.refresh(connectors: connectors())
            }
    }
}

/// The tab shell's drawer. A `Binding` snapshots its current value when it is
/// created, so building `Bindable(sidebarBox).drawerIsOpen` inside
/// `ChatShellView.body` read `ChatSidebarBox.state` there and re-ran the shell
/// on every drawer motion (b1905: shellBody=1, `\ChatSidebarBox.state
/// changed`). Built here, only this leaf re-runs; the page closures are the
/// shell's, and the tab host behind them is `.equatable()`.
private struct ChatTabDrawer<Header: View, Sidebar: View, Content: View>: View {
    let sidebar: ChatSidebarBox
    @ViewBuilder let header: (EdgeInsets) -> Header
    @ViewBuilder let sidebarContent: (EdgeInsets) -> Sidebar
    @ViewBuilder let content: (EdgeInsets) -> Content

    var body: some View {
        SidebarDrawer(
            isOpen: Bindable(sidebar).drawerIsOpen,
            presentation: .drawer,
            configuration: .chat,
            initiallyOpen: { [sidebar] in sidebar.untrackedState.isOpen(in: .drawer) },
            // The tab shell's card is always `ShellTabsHost`, which attaches
            // its UIKit surface; seat the card in that mode from the first
            // frame so the attach never re-parents (and remounts) the pages.
            cardHostAttaches: true,
            sidebarHeader: header,
            sidebar: sidebarContent,
            content: content)
    }
}

private struct NewSessionLoadKey: Equatable {
    let target: NewSessionRefreshKey?
    let presentationID: UUID
}

struct ChatShellPlaceholderPage: View {
    let isConnecting: Bool
    let title: String
    let onOpenSidebar: () -> Void
    var showsMenuButton = true

    var body: some View {
        Color(.systemBackground)
            .overlay {
                if isConnecting {
                    Label(String(localized: "正在连接，首次同步后即可保留本地内容"), appSymbol: "network")
                        .font(.footnote).foregroundStyle(.secondary).padding(24)
                }
            }
            .modifier(ChatPageToolbar(title: title, onMenu: onOpenSidebar,
                showsMenuButton: showsMenuButton))
    }
}

#Preview {
    ChatShellView()
        .environment(AppState())
        .preferredColorScheme(.dark)
}


/// Drawer open/layout state, observed only by the drawer binding and the
/// visibility leaf so a drawer motion does not re-run `ChatShellView.body`.
@MainActor @Observable
final class ChatSidebarBox {
    var state = ChatSidebarState() {
        didSet { untrackedState = state }
    }
    /// The same state without a dependency (the drawer's one-shot initial
    /// value, the body-cause probe).
    @ObservationIgnored private(set) var untrackedState = ChatSidebarState()
    var untrackedIsOpen: Bool { untrackedState.isOpen }

    /// The tab shell's drawer flag (the tab shell is always the compact
    /// drawer layout). Bound by key path, not by `Binding(get:set:)`: a
    /// closure binding is compared by reading its value while the shell body
    /// updates, which subscribed `ChatShellView.body` — and through it the
    /// tab pages' hosting root — to every drawer commit (b1895:
    /// `shell.body.cause sidebar`, shellBody=tabsBody=hostSet=1 on 21 of 27
    /// drawer motions). A key-path binding compares by location.
    var drawerIsOpen: Bool {
        get { state.isOpen(in: .drawer) }
        set {
            state.setLayout(.drawer)
            state.isOpen = newValue
        }
    }
}

/// The live bottom-bar tab, observed only by leaf views.
@MainActor @Observable
final class ShellTabSelection {
    var tab: ShellTab = .chat {
        didSet { untrackedTab = tab }
    }
    /// The same value, readable without registering a dependency (the host
    /// seats its bar from it once).
    @ObservationIgnored private var untrackedTab: ShellTab = .chat
    var initialTabUntracked: ShellTab { untrackedTab }
}

extension ShellPanesModel {
    func withTab(_ tab: ShellTab) -> ShellPanesModel {
        var copy = self
        copy.selectedTab = tab
        return copy
    }
}

/// Zero-size leaf owning the visible/watched session sync and the
/// `shell.tabs.active` line. It is the only view in the shell's own body that
/// reads `ShellTabSelection.tab`, so a tab tap re-runs it and nothing above.
private struct ShellSessionVisibilitySync: View {
    let selection: ShellTabSelection
    let panes: ShellPanesModel
    let sidebar: ChatSidebarBox
    let sceneActive: Bool
    let tabShellActive: Bool
    let legacySessionID: V2SessionID?
    let onVisible: (V2SessionID?) -> Void
    let onWatched: (V2SessionID?) -> Void
    let onTabChanged: (ShellTab) -> Void

    var body: some View {
        let tab = selection.tab
        let obscured = sidebar.state.obscuresDetail
        let live = panes.withTab(tab)
        let watched = tabShellActive ? live.visibleSessionId(obscured: false) : legacySessionID
        let visible: V2SessionID? = {
            guard sceneActive else { return nil }
            if tabShellActive { return live.visibleSessionId(obscured: obscured) }
            return obscured ? nil : legacySessionID
        }()
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: tab, initial: true) { old, next in
                ClientDiagnosticsLog.shared.record(
                    kind: "shell.tabs.active",
                    detail: ["tab": next.rawValue],
                    dedupe: false)
                if old != next { onTabChanged(next) }
            }
            .onChange(of: visible, initial: true) { _, id in onVisible(id) }
            .onChange(of: watched, initial: true) { _, id in onWatched(id) }
    }
}

extension ChatShellView: Equatable {
    /// The shell takes no inputs; see `RootView`.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }
}
