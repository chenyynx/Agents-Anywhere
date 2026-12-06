import SwiftUI
import UIKit

nonisolated enum WikiRoute: Hashable {
    case domain(String)
    case note(String)
    /// A note that was just created: open the editor as soon as the page loads.
    case newNote(String)
    /// The relationship graph over the current vault.
    case graph
    /// Recently deleted items, restore / purge / empty.
    case trash
}

/// The folder a new note is being written into.
nonisolated struct WikiComposeTarget: Identifiable {
    let id = UUID()
    let folder: String
}

/// The Wiki tab. Lands on the current vault's domain cards; the vault switcher
/// is a system menu on the title, not a management page. Pushed pages are the
/// domain tree and the note itself.
struct WikiRootView: View {
    let onMenu: () -> Void
    /// Switches to Chat's new-session page with the kickoff draft.
    /// Returns false when the composer already holds a draft.
    let onStartSession: (String) -> Bool

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.shellTabVisible) private var shellTabVisible
    /// The scene phase, kept outside `@Environment`: an environment value
    /// re-runs this whole (always-mounted) tab root on every background /
    /// foreground change (2026-12-06 foreground stall). `WikiScenePhaseRelay`
    /// reads it in a zero-size leaf and hands it here.
    @State private var scene = WikiScenePhaseBox()
    @AppStorage("aa.wiki.guide.seen") private var guideSeen = false
    @State private var model: WikiModel?
    /// Latest visibility the shell asked for. Kept outside the long-running
    /// `prepare` task: environment values captured by that task are a stale
    /// snapshot, while `onChange(initial:)` is re-evaluated with the body.
    @State private var realtimeWanted = false
    /// `prepare()` owns the first scan; until it returns, a tab-visible
    /// `refreshIfStale` would walk the vault a second time at launch.
    @State private var prepared = false
    @State private var path: [WikiRoute] = []
    @State private var showsFirstRun = false
    /// First-run flow is on its setup stage: the bar shows back, not the drawer.
    @State private var firstRunAtSetup = false
    @State private var showsFlow = false
    @State private var flowAtSetup = false
    @State private var composeTarget: WikiComposeTarget?
    @State private var createdNotePath: String?
    @State private var createdNotice: String?
    @State private var removeTarget: WikiVault?
    @State private var showsReorder = false
    @State private var nameAction: WikiNameAction?
    @State private var uploadTarget: WikiUploadTarget?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let model {
                    content(model)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .modifier(
                ChatPageToolbar(
                    // The menu already carries the vault name; a navigation
                    // title would draw a second copy of it.
                    title: hasVaultMenu ? "" : String(localized: "Wiki"),
                    leadingTitle: vaultTitleMenu,
                    onMenu: onMenu,
                    showsMenuButton: !firstRunBackShown
                )
            )
            .toolbar { firstRunBackToolbar }
            .toolbar { trailingToolbar }
            .navigationDestination(for: WikiRoute.self) { route in
                if let model {
                    switch route {
                    case .domain(let folder):
                        WikiDomainScreen(
                            model: model,
                            folder: folder,
                            path: $path,
                            onCompose: { target in
                                composeFromMenu(target)
                            }
                        )
                    case .note(let notePath):
                        WikiNoteScreen(model: model, path: notePath, navigation: $path)
                    case .newNote(let notePath):
                        WikiNoteScreen(
                            model: model,
                            path: notePath,
                            navigation: $path,
                            startsEditing: true
                        )
                    case .graph:
                        WikiGraphScreen(model: model, path: $path)
                    case .trash:
                        WikiTrashScreen(model: model)
                    }
                }
            }
        }
        .task { await prepare() }
        .sensoryFeedback(.selection, trigger: path.count)
        // M1 substitute for the realtime watcher: re-scan when the tab comes
        // back, unless the last walk is still fresh; pull/⋮/retry force a scan.
        // Re-walking a few hundred files on every switch is a tab-switch cost.
        .onChange(of: shellTabVisible, initial: true) { _, visible in
            realtimeWanted = visible && scene.phase == .active
            guard let model else { return }
            if visible {
                model.updateClient(
                    appState.makeWikiClient(),
                    mirrorDirectory: appState.wikiMirrorDirectory
                )
            }
            // After `updateClient`: the first socket must use the rebuilt
            // client, not the previous account's stack.
            applyRealtime()
            // The initial fire runs alongside `prepare()`; that path owns the
            // first scan. A refresh here would walk the vault twice at launch.
            // `prepared` (not `hasLoadedOnce`) keeps a failed first scan
            // retryable on the next tab return.
            guard visible, prepared else { return }
            Task { await model.refreshIfStale() }
        }
        .background { WikiScenePhaseRelay { phase in
            // Equal values still invalidate a `@State` / observable write, and
            // this view is a permanently mounted tab root: the relay must be a
            // no-op when nothing it feeds actually changed (a7a9a3cd0 moved the
            // phase here to stop the shell rebuilding; an unconditional write
            // would keep rebuilding this page instead).
            if scene.phase != phase { scene.phase = phase }
            let wantsRealtime = shellTabVisible && phase == .active
            if realtimeWanted != wantsRealtime { realtimeWanted = wantsRealtime }
            guard let model else { return }
            if phase == .active, shellTabVisible {
                // Services may have been rebuilt while backgrounded (account
                // switch, token refresh); a stale client must not own the
                // first socket when the app returns.
                model.updateClient(
                    appState.makeWikiClient(),
                    mirrorDirectory: appState.wikiMirrorDirectory
                )
            }
            applyRealtime()
        } }
        .sheet(isPresented: $showsReorder) {
            if let model {
                WikiReorderSheet(model: model)
            }
        }
        .sheet(item: $nameAction) { action in
            if let model {
                WikiNameSheet(model: model, action: action) { _ in }
            }
        }
        .sheet(item: $uploadTarget) { target in
            if let model {
                WikiUploadSheet(model: model, folder: target.folder)
            }
        }
        .fullScreenCover(isPresented: $showsFlow) { flowCover }
        .fullScreenCover(item: $composeTarget, onDismiss: {
            // Push only after the composer has fully dismissed; a navigation
            // update inside a presented cover can be lost.
            guard let pending = createdNotePath else { return }
            self.createdNotePath = nil
            path.append(.note(pending))
        }) { target in
            if let model {
                WikiNewNoteScreen(model: model, folder: target.folder) { summary in
                    createdNotePath = summary.path
                    composeTarget = nil
                }
            }
        }
        .noticeRouter(.toast, title: String(localized: "Wiki created"), message: $createdNotice,
                      tone: .success, dismissTitle: String(localized: "OK"))
        .confirmationDialog(
            "移除 Wiki 库",
            isPresented: removeBinding,
            titleVisibility: .visible,
            presenting: removeTarget
        ) { vault in
            Button("移除", role: .destructive) {
                Task {
                    if let model { await model.removeVault(vault) }
                }
            }
            Button("取消", role: .cancel) { removeTarget = nil }
        } message: { vault in
            Text("从列表移除「\(vault.name)」？只从这台手机移除，设备上的文件不受影响；以后可以用同一路径重新添加。")
        }
        .popupHaptic(removeTarget != nil)
    }

    // MARK: - Toolbar

    /// The vault switcher sits in the leading slot, not `.principal`: a Menu
    /// in the principal slot gets a second settle from iOS 26 when it
    /// dismisses, which read as the title jumping on every vault switch.
    private var hasVaultMenu: Bool {
        guard let model else { return false }
        return !model.vaults.isEmpty
    }

    private var vaultTitleMenu: AnyView? {
        guard hasVaultMenu, let model else { return nil }
        return AnyView(
            WikiVaultTitleMenu(
                model: model,
                onNew: { startFlowFromMenu(atSetup: true) },
                onLearn: { startFlowFromMenu(atSetup: false) },
                onRemove: requestRemove
            )
        )
    }

    private var firstRunBackShown: Bool { showsFirstRun && firstRunAtSetup }

    /// One leading control at a time: on the first-run setup stage the
    /// drawer button gives way to back (2026-12-03 screenshot showed both).
    @ToolbarContentBuilder private var firstRunBackToolbar: some ToolbarContent {
        if firstRunBackShown {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    firstRunAtSetup = false
                } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel(String(localized: "返回"))
            }
        }
    }

    @ToolbarContentBuilder private var trailingToolbar: some ToolbarContent {
        if let model, model.current != nil {
            ToolbarItemGroup(placement: .topBarTrailing) {
                WikiMoreMenu(
                    model: model,
                    onReorder: showReorderFromMenu,
                    onGraph: showGraphFromMenu,
                    onNewFolder: { presentNameAction(.newFolder(parent: "")) },
                    onUpload: { presentUpload(folder: "") },
                    onTrash: showTrashFromMenu
                ) {
                    composeFromMenu("")
                }
                Button {
                    composeTarget = WikiComposeTarget(folder: "")
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel(String(localized: "New Note"))
            }
        }
    }

    // MARK: - Content

    @ViewBuilder private func content(_ model: WikiModel) -> some View {
        if showsFirstRun {
            WikiCreateFlowView(
                model: model,
                connectors: appState.connectors,
                startAtSetup: false,
                canClose: false,
                inlineSetup: $firstRunAtSetup,
                onCreated: handleCreated
            )
        } else if model.current == nil {
            WikiEmptyStateView(
                onCreate: { startFlow(atSetup: true) },
                onLearn: { startFlow(atSetup: false) }
            )
        } else {
            WikiHomeScreen(
                model: model,
                path: $path,
                onCompose: { folder in
                    composeTarget = WikiComposeTarget(folder: folder)
                }
            )
        }
    }

    @ViewBuilder private var flowCover: some View {
        if let model {
            WikiCreateFlowView(
                model: model,
                connectors: appState.connectors,
                startAtSetup: flowAtSetup,
                canClose: true,
                onCreated: handleCreated
            )
        }
    }

    // MARK: - Bindings


    private var removeBinding: Binding<Bool> {
        Binding(get: { removeTarget != nil }, set: { if !$0 { removeTarget = nil } })
    }

    // MARK: - Actions

    private func startFlow(atSetup: Bool) {
        flowAtSetup = atSetup
        showsFlow = true
    }

    /// Menu actions run while the menu is still dismissing; presenting a cover
    /// in the same update can be swallowed. Give it the same beat the old
    /// context menus used.
    private func startFlowFromMenu(atSetup: Bool) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            startFlow(atSetup: atSetup)
        }
    }

    private func showReorderFromMenu() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            showsReorder = true
        }
    }

    /// Same beat as the other menu actions: pushing while the menu is still
    /// dismissing gets swallowed by the navigation update.
    private func showGraphFromMenu() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            path.append(.graph)
        }
    }

    private func showTrashFromMenu() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            path.append(.trash)
        }
    }

    private func presentNameAction(_ action: WikiNameAction) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            nameAction = action
        }
    }

    private func presentUpload(folder: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            uploadTarget = WikiUploadTarget(folder: folder)
        }
    }

    private func composeFromMenu(_ folder: String) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            composeTarget = WikiComposeTarget(folder: folder)
        }
    }

    /// The menu is still dismissing when its action runs; give it a beat before
    /// presenting the confirmation, or the dialog is swallowed.
    private func requestRemove(_ vault: WikiVault) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(280))
            removeTarget = vault
        }
    }

    /// 创建成功后跳新会话页；输入框已有草稿时不覆盖，留在 Wiki 里提示路径。
    private func handleCreated(_ vault: WikiVault) {
        showsFlow = false
        showsFirstRun = false
        firstRunAtSetup = false
        // The scaffold scan happened before the agent wrote anything; do not
        // show an empty vault as "fresh" when the user comes back.
        model?.invalidateScanFreshness()
        if onStartSession(kickoff(for: vault)) { return }
        let message = "Wiki 已创建：\(vault.root)。输入框已有内容，草稿未改动。"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            createdNotice = message
        }
    }

    private func kickoff(for vault: WikiVault) -> String {
        switch WikiTemplate(rawValue: vault.template) ?? .notes {
        case .notes:
            return "我的 Wiki 建好了：\(vault.root)。里面放了收件箱、笔记和附件，先读使用说明和 AGENTS.md，然后帮我建第一篇笔记。"
        case .notesPersona:
            return "我的 Wiki 建好了：\(vault.root)。里面的「关于我」还是空的，请带我填：每次问两三个问题，确认后再写入；不想回答的直接跳过，留空就好。"
        case .knowledgeBase:
            return "我的 Wiki 建好了：\(vault.root)。里面已经分好 raw/ 和三类笔记，先读 AGENTS.md，然后问我最近在读什么，带我走一遍从素材到笔记的过程。"
        case .empty:
            return "我的 Wiki 建好了：\(vault.root)。先看一下目录结构，然后告诉我怎么开始。"
        }
    }

    // MARK: - Lifecycle

    private func prepare() async {
        let client = appState.makeWikiClient()
        let mirrorDirectory = appState.wikiMirrorDirectory
        if model == nil {
            model = WikiModel(client: client, mirrorDirectory: mirrorDirectory)
        } else {
            model?.updateClient(client, mirrorDirectory: mirrorDirectory)
        }
        if !guideSeen {
            showsFirstRun = true
            guideSeen = true
        }
        await model?.loadIfNeeded()
        // The initial `onChange` may have run before the model existed; apply
        // its latest decision now that the model and client are ready.
        applyRealtime()
        prepared = true
    }

    private func applyRealtime() {
        model?.setRealtimeVisible(realtimeWanted)
    }
}

// MARK: - Vault title menu

/// The vault switcher: a native menu on the title. Switching is one tap; the
/// destructive remove action lives one level down so a crowded menu cannot
/// drop a library by accident.
private struct WikiVaultTitleMenu: View {
    let model: WikiModel
    let onNew: () -> Void
    let onLearn: () -> Void
    let onRemove: (WikiVault) -> Void

    @Environment(\.colorScheme) private var scheme

    /// Two vaults may share a display name; the menu has no subtitle slot, so
    /// duplicate names (and only those) grow the root path as a suffix.
    private func displayName(for vault: WikiVault) -> String {
        model.vaults.filter { $0.name == vault.name }.count > 1
            ? "\(vault.name) · \(vault.root)"
            : vault.name
    }

    /// The leading toolbar item is sized by its label. An intrinsic-width
    /// label re-lays out every time the vault name changes width, so the
    /// switcher visibly bumped sideways on a switch. The title block below
    /// reserves the widest vault name's rendered width (hidden copies laid
    /// out by SwiftUI itself, so Dynamic Type and font traits match exactly)
    /// and only swaps the visible text inside that fixed width.
    private var titleSlotCap: CGFloat {
        min(210, UIScreen.main.bounds.width * 0.48)
    }

    #if AA_TIMELINE_PROBE
    /// Probe-only: the title slot's global frame across a vault switch. If x
    /// still moves here, the bump is the toolbar moving the item, not the
    /// label changing width.
    private func logTitleFrame(_ frame: CGRect, phase: String) {
        ClientDiagnosticsLog.shared.record(
            kind: "wiki.vault.title.frame",
            detail: [
                "phase": phase,
                "x": String(format: "%.1f", frame.origin.x),
                "y": String(format: "%.1f", frame.origin.y),
                "w": String(format: "%.1f", frame.size.width),
                "h": String(format: "%.1f", frame.size.height),
                "vault": model.current?.id ?? ""
            ],
            dedupe: false
        )
    }
    #endif

    var body: some View {
        Menu {
            ForEach(model.vaults) { vault in
                Button {
                    // Let the menu finish its dismissal before swapping the
                    // vault; doing both in the same frames drops the switch.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        await model.open(vault)
                    }
                } label: {
                    if model.current?.id == vault.id {
                        Label(displayName(for: vault), systemImage: "checkmark")
                    } else {
                        Text(displayName(for: vault))
                    }
                }
            }

            Divider()

            Button(action: onNew) {
                Label("新建 Wiki 库", menuSymbol: "anthropicon.add")
            }
            Button(action: onLearn) {
                Label("了解 Wiki", menuSymbol: "anthropicon.info")
            }

            if !model.vaults.isEmpty {
                Divider()
                Menu {
                    ForEach(model.vaults) { vault in
                        Button(role: .destructive) {
                            onRemove(vault)
                        } label: {
                            Text(
                                vault.id == model.current?.id
                                    ? "\(displayName(for: vault))（当前）"
                                    : displayName(for: vault)
                            )
                        }
                    }
                } label: {
                    Label("移除库", menuSymbol: "anthropicon.trash")
                }
            }
        } label: {
            HStack(spacing: 5) {
                WikiSyncCloud(
                    color: model.scanErrorMessage == nil
                        ? DevicePageStyle.success(scheme)
                        : WikiStyle.amber(scheme)
                )
                ZStack(alignment: .leading) {
                    // Hidden copies of every vault name reserve the widest
                    // rendered width; SwiftUI lays them out with the same
                    // font and Dynamic Type as the visible title.
                    ForEach(model.vaults) { vault in
                        ChatToolbarTitle(title: displayName(for: vault))
                            .hidden()
                            .accessibilityHidden(true)
                    }
                    ChatToolbarTitle(title: model.current?.name ?? String(localized: "Wiki"))
                        // A name past the cap shrinks a little before it
                        // truncates, so long vault names stay readable.
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: titleSlotCap, alignment: .leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            #if AA_TIMELINE_PROBE
            .background {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .global)
                    Color.clear
                        .onAppear { logTitleFrame(frame, phase: "appear") }
                        .onChange(of: frame) { _, newFrame in
                            logTitleFrame(newFrame, phase: "move")
                        }
                }
            }
            #endif
        }
    }
}

/// The synced cloud in front of the vault name: green when healthy, amber
/// when the last scan failed. It stays still on purpose — the pulse made the
/// title area read as moving while a vault switch kicked off a scan.
private struct WikiSyncCloud: View {
    let color: Color

    var body: some View {
        AppSymbol("anthropicon.cloud", size: 15)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

/// Plain holder: writing the phase must not invalidate `WikiRootView`.
private final class WikiScenePhaseBox {
    var phase: ScenePhase = .active
}

/// Reads the scene phase in a leaf and reports each change (and the first
/// value), so the tab root never depends on it.
private struct WikiScenePhaseRelay: View {
    let onChange: (ScenePhase) -> Void
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: scenePhase, initial: true) { _, phase in onChange(phase) }
    }
}
