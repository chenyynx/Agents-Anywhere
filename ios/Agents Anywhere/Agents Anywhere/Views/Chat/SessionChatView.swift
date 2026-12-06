import Combine
import SwiftUI
import QuickLook
import UIKit

struct SessionChatView: View, Equatable {
    /// Shell-owned, so switching tabs (or a rebuilt page) keeps the session
    /// model, its live observer and its reader anchor.
    let model: SessionChatModel
    private let sessionIdentity: V2SessionModel
    let deviceName: String?
    let fallbackTitle: String?
    let fallbackRuntimeName: String?
    /// The tab page this page is mounted in; reader positions are kept per
    /// page so both tabs can show the same session.
    let paneRole: ChatPaneRole
    /// A per view-instance token. `session.page.appear`/`disappear` carry it:
    /// the same token across a disappear/appear pair proves the tab switch kept
    /// the page mounted, while a new token proves the page was rebuilt.
    /// The selection cannot tell those apart — the bar's commit can land after
    /// the hidden page's onDisappear (b1660 log: 24 switches, every
    /// disappearing page still read active=1 at onDisappear), which is only
    /// possible while the page is alive.
    @State private var pageMountToken = SessionChatView.newMountToken()
    /// Diagnostic-only: the page's busy inputs for the send-key slide trail.
    @State private var composerBusyDiagnostics = ComposerDiagnosticsProbe()
    let onMenu: () -> Void
    /// A pushed session leaves the leading slot to the system back button (and
    /// its native swipe); the Chat-tab root keeps the drawer hamburger.
    let showsMenuButton: Bool
    /// Pin/unpin from the trailing menu (pp 2026-11-19). The current value
    /// rides `session.metadata.pinned`, refreshed through the dashboard push,
    /// so the item's title flips without local state.
    let onTogglePinned: (Bool) -> Void
    /// The bottom-tab shell leaves an 8 pt gap between the composer bar and
    /// the Liquid Glass tab bar; the legacy drawer shell sits on the home
    /// indicator and needs none.
    @Environment(\.shellTabBarActive) private var shellTabBarActive
    /// The tab shell keeps visited pages mounted and flips this instead of
    /// removing them (b1695: a removed page is re-rasterised on return, which
    /// froze the screen for 200–575 ms). The legacy drawer leaves it true and
    /// keeps using onAppear/onDisappear.
    @Environment(\.shellTabVisible) private var shellTabVisible
    @Environment(\.shellTabTransitionGate) private var shellTabTransitionGate
    private var shellTabTransitioning: Bool { shellTabTransitionGate?.isActive ?? false }
    /// The drawer's motion: a stable reference. Read only inside callbacks
    /// (untracked `current…`), never in body, so a drawer flip does not
    /// re-run this page.
    @Environment(\.drawerMotion) private var drawerMotion
    /// The last visibility this page acted on; nil until the first onAppear.
    @State private var pageVisibility: Bool?
    /// A turn that ends while the tab is hidden never plays the completion
    /// cue (it is visibility-gated); remember it so the end of the replay the
    /// reader comes back to still gets a light tap (pp 2026-11-30).
    @State private var replayCueArmed = false
    @State private var replayCueTick = 0
    @State private var sheet: SessionSheet?
    @State private var expandedNoticeID: String?
    /// The end-of-turn band is state-derived, so opening an old session
    /// rebuilds it. Only a live turn-end should animate it in; the initial
    /// opening presentation lands statically.
    @State private var turnBandAnimationArmed = false
    /// Whether the transcript must ignore keyboard-driven bottom insets. The
    /// outline panel's search field raises the window keyboard, which reaches
    /// this page's safe area too; an at-bottom transcript then followed it,
    /// moving contentInset and offset together by the keyboard height inside
    /// the keyboard's animation transaction (pp 2026-11-21: "我在大纲页弹键盘，
    /// 只要聊天页在底部，聊天页就跟着弹起来"; b1407 `timeline.mover` inset
    /// 60 ↔ 355 on every show/hide). The keyboard belongs to the sheet.
    @State private var outlineKeyboardInsetFreeze = false
    /// True from a keyboard's will-show until its did-hide: a hide still
    /// animating must never be recorded as a keyboard-free bottom.
    @State private var windowKeyboardVisible = false
    /// Flips at will-show/will-hide (not did-hide) so the tab-bar gap moves
    /// inside the keyboard animation instead of adding an 8 pt step after the
    /// keyboard is already gone.
    @State private var keyboardOnScreen = false
    /// The page's bottom inset last seen with no keyboard on screen.
    @State private var keyboardFreeBottomInset: CGFloat?
    /// The page's frame in global coordinates — a question card may fill it
    /// between the navigation safe area and the keyboard.
    @State private var pageFrame: CGRect?
    /// The keyboard's top edge in window coordinates (nil while hidden).
    @State private var keyboardTop: CGFloat?
#if AA_TIMELINE_PROBE
    @State private var diagnosticsHUDVisible = false
#endif
    /// Shared app-level loader for the instant image viewer: one disk cache and
    /// one in-flight table per signed-in session (owned by V2ClientServices),
    /// reused by every session view.
    private let imageLoader: AttachmentImageLoader
    private let fileService: V2WorkspaceFilesService
    private let detailService: V2SessionDetailService
    private enum SessionSheet: Identifiable {
        case notices, details, files, contextUsage, outline
        /// The Changes sheet; `turnId` is the turn the end-of-turn band
        /// summarized, which its "本轮编辑" item then reads.
        case changes(turnId: V2TurnID?)
        /// The hidden animation lab, opened by the composer's `/1013`.
        case animationLab
        /// The SubAgent panel: the anchor card id plus its entry point. The
        /// capsule (entry A) lists every active card; a timeline card (entry B)
        /// shows that one card's detail alone (pp 2026-10-08).
        case subagents(String, fromCapsule: Bool)
        case preview(SessionFileReference, root: String? = nil)
        /// The instant image viewer: opens on the thumbnail the bubble already
        /// decoded (nil when it has none) while the loader serves the original.
        /// `localData` carries the original bytes for an image still held
        /// locally (an optimistic send with no `openUrl` yet); when present the
        /// viewer decodes it directly and skips the loader entirely.
        case attachmentImage(V2AttachmentContent, image: UIImage?, tappedAt: Date, localData: Data? = nil)
        var id: String {
            switch self {
            case .notices: "notices"
            case .details: "details"
            case .files: "files"
            case .contextUsage: "contextUsage"
            case .outline: "outline"
            case .changes: "changes"
            case .animationLab: "animationLab"
            case .subagents(let cardID, let fromCapsule): "subagents:\(fromCapsule ? "capsule" : "card"):\(cardID)"
            case .preview(let reference, let root): "file:\(root ?? ""):\(reference.id)"
            case .attachmentImage(let file, _, _, _): "attachment:\(file.fileId ?? file.cacheKey)"
            }
        }
    }
    @State private var previewURL: URL?
    /// The outline panel's one-shot scroll request; the timeline consumes it.
    @State private var outlineJump = ConversationOutlineJumpRequest()
    @State private var previewDirectory: URL?
    @State private var isDownloading = false
    /// The trailing slot shows the context ring once any reading exists
    /// (live, connector cache, or timeline estimate); until then the folder
    /// occupies it and opens the file manager. A hidden page skips the
    /// estimate: it maps every held row and the toolbar is not on screen.
    private var showsContextRing: Bool {
        guard pageVisibility != false else { return false }
        return model.displayedContextUsage != nil
    }

    private func trailingSlotAction() {
        sheet = showsContextRing ? .contextUsage : .files
    }

    /// The welcome line shows only for a settled, genuinely empty page — a
    /// queued message counts as content even before its timeline rows exist,
    /// and a window with older items is not empty: it is a partial window the
    /// reader can page back from (C0). Kept out of the overlay's ViewBuilder:
    /// the multi-way conjunction inside a builder pushes the type checker past
    /// its budget (it timed out once).
    private var showsEmptyState: Bool {
        model.isOpeningReady && model.timeline.rows.isEmpty && !model.session.canLoadOlder
            && model.timeline.pendingMessages.isEmpty && model.session.sendQueue.isEmpty
    }

#if AA_TIMELINE_PROBE
    /// Live values the probe store cannot read on its own. Reading the
    /// session here also makes the HUD refresh when pending/window state
    /// changes.
    private var diagnosticsContext: DiagnosticsContext {
        DiagnosticsContext(
            sessionID: session.id,
            sessionTitle: session.metadata?.title,
            runtimeStatus: session.runtime.state?.status.rawValue,
            pendingCount: session.pendingMessages.count,
            hasOlder: session.hasOlderItems || session.localOlderAvailable,
            hasNewer: session.hasNewerItems,
            historyPaging: session.isLoadingHistory)
    }
#endif

    /// The timeline branch lives in its own method for the same reason the
    /// dock does: adding the second initializer inline pushes the enclosing
    /// `Group` past the type checker's budget.
    @ViewBuilder private func timelineView() -> some View {
        // Both rendering modes run on the collection engine (pp 2026-10-29);
        // the retired SwiftUI Chat container is no longer reachable.
        // [E] The official transcript reads its safe area from a
        // GeometryReader inside the page chrome: the composer bar has
        // already extended the safe area here, and the ignore below only
        // removes it from the child's layout. The probe (run 40353074977)
        // measured this proxy at exactly bar + home indicator + keyboard,
        // delivered once per change inside the keyboard's animation
        // transaction. The controller turns it into the official content
        // inset; the list itself is a full-screen bleed.
        GeometryReader { proxy in
            TimelineChatTimelineView(model: model,
                onAttachment: openAttachment, onFile: openFile,
                onOpenLink: openBodyLink,
                onSubAgent: { sheet = .subagents($0, fromCapsule: false) },
                jumpRequest: outlineJump,
                safeAreaInsets: timelineSafeAreaInsets(proxy),
                turnBandInset: turnSummaryBandInset,
                renderMode: renderMode,
                paneRole: paneRole)
                .equatable()
                .overlay(alignment: .bottom) {
                    turnSummaryBandOverlay(bottomInset: timelineSafeAreaInsets(proxy).bottom)
                }
                // The command card floats over the page, not inside the
                // composer's overlay: an overlay drawn outside its base frame
                // renders but cannot be tapped. The timeline fills the screen,
                // so this base owns the hit area; the anchor is the measured
                // composer dock top (see `CommandPanelAnchoring`), placing the
                // card 16 pt above the composer glass with the keyboard up or
                // down.
                .overlay(alignment: .bottom) {
                    let anchor = commandPanelAnchor(proxy: proxy)
                    CommandSuggestionPanel(chat: model, draft: session.composer,
                        forced: $showsCommandMenu, controls: controls, editor: composerEditor,
                        availableHeight: anchor.availableHeight)
                        .padding(.bottom, anchor.bottomPadding)
                }
                // The bridge owns one adapter for its lifetime; a mode switch
                // must rebuild it, exactly like the old switch rebuilt the
                // branch it replaced.
                // The rebuilt bridge notices the renderer change itself
                // (`takeOpeningRenderModeChange`) and lands at the bottom.
                .id(renderModeRaw)
                // K3: a tap on empty transcript space resigns the composer.
                // The keyboard state lives in this leaf, so arming it never
                // re-evaluates the page body (the retired Chat container kept
                // the same rule; the Code timeline had lost the gesture).
                .modifier(TranscriptKeyboardDismiss(pane: paneRole))
                .ignoresSafeArea([.container, .keyboard], edges: [.top, .bottom])
                // Measure the expanded base the card draws in. Global frames
                // give the anchor one coordinate system: the card clears the
                // measured composer dock top, and its free height runs from
                // the same base top to that dock. Insets are only the
                // pre-measurement fallback.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    panelBaseTop = frame.minY
                    panelBaseBottom = frame.maxY
                }
                .onChange(of: showsCommandMenu) { _, open in
                    guard open else { return }
                    recordCommandPanelGeometry(proxy: proxy)
                }
                .onAppear {
                    // Seed the freeze base on the first keyboard-free pass.
                    if keyboardFreeBottomInset == nil {
                        keyboardFreeBottomInset = proxy.safeAreaInsets.bottom
                    }
                }
                .onChange(of: proxy.safeAreaInsets.bottom) { _, bottom in
                    // Only a genuinely keyboard-free bottom seeds the base.
                    if !windowKeyboardVisible && !outlineKeyboardInsetFreeze {
                        keyboardFreeBottomInset = bottom
                    }
                }
                .onChange(of: isOutlineSheetPresented) { _, presented in
                    // The outline owns the keyboard for as long as it is up;
                    // the freeze outlives the sheet when it closes with the
                    // keyboard still on screen, and lifts on the keyboard's
                    // did-hide above.
                    if presented {
                        if !windowKeyboardVisible {
                            keyboardFreeBottomInset = proxy.safeAreaInsets.bottom
                        }
                        outlineKeyboardInsetFreeze = true
                    } else if !windowKeyboardVisible {
                        outlineKeyboardInsetFreeze = false
                    }
                }
        }
    }

    /// The outline panel is the one sheet whose keyboard must not reach the
    /// transcript behind it.
    private var isOutlineSheetPresented: Bool {
        if case .outline? = sheet { return true }
        return false
    }

    /// The safe area handed to the transcript. While the outline drives the
    /// keyboard, the bottom stays on the last keyboard-free value so the
    /// at-bottom transcript does not follow a keyboard that is not its own.
    private func timelineSafeAreaInsets(_ proxy: GeometryProxy) -> EdgeInsets {
        var insets = proxy.safeAreaInsets
        if outlineKeyboardInsetFreeze, let frozen = keyboardFreeBottomInset {
            insets.bottom = frozen
        }
        // A keyboard transition can deliver a transient bottom of 0 (b1673
        // probe: 68 → 0 → 68 inside one dismissal) and the list followed it
        // down and back. The page always rides above the composer and the
        // home indicator, so 0 is never a resting value — hold the last
        // keyboard-free one through the dip.
        if insets.bottom <= 0.5, let last = keyboardFreeBottomInset, last > 0.5 {
            insets.bottom = last
        }
        return insets
    }

    private func commandPanelAnchor(proxy: GeometryProxy) -> CommandPanelAnchoring {
        CommandPanelAnchoring.resolve(
            baseTop: panelBaseTop, baseBottom: panelBaseBottom,
            insetBottom: proxy.safeAreaInsets.bottom,
            height: proxy.size.height)
    }

    /// One line per open. If the card ever fails to draw with the keyboard up,
    /// these numbers separate a wrong anchor from a wrong height without
    /// re-deriving what safe-area insets meant on that build.
    private func recordCommandPanelGeometry(proxy: GeometryProxy) {
        let anchor = commandPanelAnchor(proxy: proxy)
        ClientDiagnosticsLog.shared.record(
            kind: "composer.panel.geometry",
            sessionID: model.session.id,
            detail: [
                "available": String(Int(anchor.availableHeight.rounded())),
                "padding": String(Int(anchor.bottomPadding.rounded())),
                "baseTop": panelBaseTop.map { String(Int($0.rounded())) } ?? "nil",
                "baseBottom": panelBaseBottom.map { String(Int($0.rounded())) } ?? "nil",
                "insetTop": String(Int(proxy.safeAreaInsets.top.rounded())),
                "insetBottom": String(Int(proxy.safeAreaInsets.bottom.rounded())),
                "height": String(Int(proxy.size.height.rounded())),
                "focused": session.composer.isFocused ? "1" : "0",
            ])
    }

    /// The page's layering, in its own method: the `GeometryReader` closure's
    /// overlays, safe-area bar and background are the last big view-builder
    /// block that used to sit inside `body` (same budget as `timelineView`).
    private func pageContent(geometry: GeometryProxy) -> some View {
        Group {
            if hasStartedLoading {
                timelineView()
                    .opacity(contentRevealed ? 1 : 0)
            } else {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
            .overlay {
                if showsEmptyState {
                    VStack(spacing: 12) {
                        Text(String(localized: "在这里继续你的任务")).foregroundStyle(.secondary)
                    }.allowsHitTesting(false)
                }
            }
            .overlay { if model.showsOpeningMask { openingMask } }
            // [E] The official composer is a bottom bar over a full-screen
            // transcript, not a list footer (chrome-composer.md §2–§3).
            // `safeAreaBar` keeps it over the content while the list
            // scrolls beneath the glass.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                composerDockArea(
                    maximumEditorHeight: min(160, max(72, geometry.size.height * 0.30)),
                    // The bar sits on the keyboard; the card may only use the
                    // room between the navigation bar and the keyboard. The
                    // card scrolls beyond this cap instead of running behind
                    // the keyboard (pp 2026-11-22).
                    maximumCardHeight: questionCardHeightLimit(geometry)
                )
                // Official spacing above the Liquid Glass tab bar. With the
                // keyboard up the tab bar is off screen and the composer sits
                // on the keyboard, so the gap only exists keyboard-down.
                .padding(.bottom, composerTabBarGap)
            }
            // [E] chrome-composer.md §4 — Code page background
            // `#F9F9F7` / `#151515`, edge to edge.
            .background(Color(uiColor: CodePageTheme.pageBackgroundUIColor)
                .ignoresSafeArea())
    }

    /// The card's ceiling. With the keyboard up it runs from the page's top
    /// (the navigation safe area) down to the keyboard's top; with the
    /// keyboard down it is a fixed 60% of the page, clamped to 320–460 pt so
    /// the card never covers the page (pp 2026-11-22). Both end 12 pt above
    /// the dock's bottom margin.
    ///
    /// `safeAreaInsets` cannot be used for the arithmetic: on device the page
    /// frame already shrinks with the keyboard *and* the insets still report
    /// it, so subtracting them shrank the card to its 160 pt floor (pp
    /// 2026-11-22: 「卡片太小了」). The keyboard frame supplies the bottom
    /// edge when the page frame itself does not move.
    private func questionCardHeightLimit(_ geometry: GeometryProxy) -> CGFloat {
        let insets = geometry.safeAreaInsets
        // The top edge is the navigation safe area. Whichever of the page
        // frame and the reported inset actually carries it, the larger one
        // is the safe choice (a page frame that already starts below the bar
        // reports a zero top inset, and a page that bleeds under the bar
        // still reports the bar).
        let top: CGFloat
        let pageBottom: CGFloat
        if let pageFrame {
            top = max(pageFrame.minY, insets.top)
            pageBottom = pageFrame.maxY
        } else {
            top = insets.top
            pageBottom = max(0, geometry.size.height - insets.bottom)
        }
        let area = max(0, pageBottom - top)
        let ceiling: CGFloat
        // The keyboard is up when its end frame sits at or above the page
        // bottom: either the page already shrank to the keyboard (the frame
        // then equals the page bottom) or the keyboard frame supplies the
        // tighter bottom. A hide reports its end frame at the screen bottom —
        // below the page — and must settle on the fixed ceiling instead of
        // ballooning for the animation.
        if let keyboardTop, keyboardTop < pageBottom + 1 {
            ceiling = max(0, min(pageBottom, keyboardTop) - top)
        } else {
            // Keyboard down: a fixed ceiling of 60% of the page, clamped, so
            // the card never covers the page. 60% sits just above the
            // keyboard-up height, so showing or hiding the keyboard moves the
            // card only a little (pp 2026-11-22).
            let fraction = area * QuestionCardMetrics.collapsedHeightFraction
            ceiling = min(area,
                          min(QuestionCardMetrics.collapsedHeightMaximum,
                              max(QuestionCardMetrics.collapsedHeightMinimum, fraction)))
        }
        return max(160, ceiling - QuestionCardMetrics.cardBottomMargin)
    }

    /// One line per keyboard change while a question card is up: the numbers
    /// separate a wrong page frame from a wrong keyboard frame on device.
    private func recordQuestionCardDock(_ geometry: GeometryProxy) {
        guard showsQuestionCard else { return }
        func number(_ value: CGFloat?) -> String {
            value.map { String(Int($0.rounded())) } ?? "nil"
        }
        ClientDiagnosticsLog.shared.record(
            kind: "question.card.dock",
            sessionID: session.id,
            detail: [
                "pageTop": number(pageFrame?.minY),
                "pageBottom": number(pageFrame?.maxY),
                "kbTop": number(keyboardTop),
                "cap": number(questionCardHeightLimit(geometry)),
                "sizeH": number(geometry.size.height),
                "insetTop": number(geometry.safeAreaInsets.top),
                "insetBottom": number(geometry.safeAreaInsets.bottom),
            ])
    }

    private static func keyboardTop(in note: Notification) -> CGFloat? {
        (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.minY
    }

    private static func keyboardAnimationDuration(_ note: Notification) -> Double {
        (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
    }

    private static func newMountToken() -> String {
        String(UUID().uuidString.prefix(6))
    }

    /// One line per page mount, plus a warning when another pane already holds
    /// the same session: that is the two-composer focus fight.
    private func recordPageAppear() {
        TabSwitchProbe.shared.mark("appear", extra: ["pane": paneRole.rawValue])
        let others = SessionPageRegistry.entered(session.id, pane: paneRole)
        let otherNames = others.map(\.rawValue).joined(separator: ",")
        ClientDiagnosticsLog.shared.record(
            kind: "session.page.appear",
            sessionID: session.id,
            detail: ["pane": paneRole.rawValue,
                     "model": String(describing: ObjectIdentifier(model)),
                     "others": otherNames,
                     "mount": pageMountToken,
                     "active": "1"],
            dedupe: false)
    }

    /// One place owns "the reader can see this page" so the two hosting
    /// shapes agree: the legacy drawer removes the page (onAppear/onDisappear)
    /// and the tab shell keeps it mounted and flips `shellTabVisible`. The
    /// guard makes either path deliver each edge exactly once — a switch that
    /// hides the page runs the leave work, a re-appear logs the mount again.
    private func setPageVisible(_ visible: Bool) {
        guard pageVisibility != visible else { return }
        pageVisibility = visible
        // A session shared by Chat and Devices stays on the full cadence while
        // either pane is visible; the last pane to leave throttles it.
        model.setPageVisible(visible, pane: paneRole)
        if visible {
            recordPageAppear()
        } else {
            recordPageHidden()
        }
    }

    /// The leave work: drop the keyboard and focus (the page keeps its view
    /// and scroll while hidden; only focus is page-owned), close a stale
    /// preview, abandon this visit's deferred reads, and take the page out of
    /// the shared-page registry so the two-composer fight stays visible in
    /// the log instead of surfacing as a dead keyboard.
    private func recordPageHidden() {
        // A flight cannot finish on a page nobody sees; reveal its row now.
        model.sendFlight.land()
        TabSwitchProbe.shared.mark("disappear", extra: ["pane": paneRole.rawValue])
        SessionPageRegistry.left(session.id, pane: paneRole)
        ClientDiagnosticsLog.shared.record(
            kind: "session.page.disappear",
            sessionID: session.id,
            detail: ["pane": paneRole.rawValue,
                     "active": "0",
                     "mount": pageMountToken,
                     "reason": "inactive"],
            dedupe: false)
        composerEditor.finishEditing()
        session.composer.isFocused = false
        if previewURL == nil { cleanPreview() }
        model.deferredItems.cancelAll()
    }

    /// Focus transitions are the signal for the keyboard that dismisses
    /// itself; the keyboard flags say whether the page believed it was up.
    /// One line per keyboard transition plus a frame window through its
    /// animation. The b1668 log showed the list inset arriving in steps
    /// (68 → 109 → 355, then a 96 pt jump 2.3 s later with the keyboard
    /// already up); this pair says whether a step belongs to the
    /// notification's own curve or to a later layout pass.
    private func recordKeyboardNotification(_ phase: String, note: Notification) {
        TabSwitchProbe.shared.begin(tab: phase == "willShow" ? "show" : "hide",
                                    kind: "keyboard.frame")
        let curve = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 0
        ClientDiagnosticsLog.shared.record(
            kind: "keyboard.notify",
            sessionID: session.id,
            detail: [
                "phase": phase,
                "pane": paneRole.rawValue,
                "durationMs": String(format: "%.0f", Self.keyboardAnimationDuration(note) * 1000),
                "curve": String(curve),
                "top": Self.keyboardTop(in: note).map { String(Int($0.rounded())) } ?? "nil",
            ],
            dedupe: false)
    }

    private func recordComposerFocus(_ focused: Bool) {
        ClientDiagnosticsLog.shared.record(
            kind: "composer.focus",
            sessionID: session.id,
            detail: ["pane": paneRole.rawValue,
                     "focused": focused ? "1" : "0",
                     "keyboardOnScreen": keyboardOnScreen ? "1" : "0",
                     "windowKeyboard": windowKeyboardVisible ? "1" : "0"],
            dedupe: false)
    }

    /// The bottom dock stack, in its own method: the composer's initializer and
    /// this chain's other closures together exceed the type checker's budget
    /// (the chain has timed it out more than once).
    /// The official tab shell keeps 8 pt between the composer capsule and the
    /// Liquid Glass bar. The keyboard owns the bottom edge when it is up, so
    /// the gap only applies keyboard-down.
    private var composerTabBarGap: CGFloat {
        shellTabBarActive && !keyboardOnScreen ? ShellTabBarMetrics.composerGap : 0
    }

    /// Official `SessionBandTranscriptInset`: the transcript's content end
    /// must sit above the floating band, not under it. Without this the band
    /// covered the last row of an at-bottom page, and the centred scroll-down
    /// control underneath it was unreachable.
    ///
    /// The bottom toast shares that floating row with the Diff pill. The pill
    /// only fades while a toast is up, but when there is no pill (a mid-turn
    /// command success) the inset used to fall to 0 and the toast covered the
    /// last row — pp 2026-12-05: the compaction divider's centred label sat
    /// behind 「指令已接受」. Reserve the row for either occupant.
    private var turnSummaryBandInset: CGFloat {
        guard !showsQuestionCard else { return 0 }
        let toastUp = BottomToastCenter.shared.toast.map { $0.host == nil } ?? false
        guard model.turnDiffStat != nil || toastUp else { return 0 }
        return TurnSummaryBand.rowHeight
    }

    /// Official `SessionBandSlot`: a bottom-aligned floating row inside the
    /// transcript's base, not the composer's. The timeline fills the screen,
    /// so this base owns the hit area — the same reason the command card
    /// below lives here. A band overlaid on the composer renders but sits
    /// outside its bounds, so taps never reach it.
    @ViewBuilder private func turnSummaryBandOverlay(bottomInset: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            // The bottom toast shares this slot (notice redesign v1 §⑥): the
            // Diff pill only fades while a toast is up, and the 52 pt
            // `turnSummaryBandInset` stays reserved for either occupant. The
            // page body reads the toast only to keep that inset; both leaves
            // still read it for their own drawing.
            BottomToastYielding {
                turnSummaryBand(model.turnDiffStat)
            }
            .frame(maxWidth: .infinity)
            BottomToastSlot()
        }
        // The overlay base ends at the screen bottom; the page inset lifts
        // the band's 8 pt bottom gap onto the composer top.
        .padding(.bottom, bottomInset)
        .animation(turnBandAnimationArmed ? .easeInOut(duration: 0.15) : nil,
                   value: model.turnDiffStat)
    }

    /// The official end-of-turn band sits between the reply's action row and
    /// the composer; it is data for the latest settled turn, never a timeline
    /// row. Running turns produce nil above, so it appears only after the turn
    /// settles. Kept out of `composerDockArea`'s body: that chain is already at
    /// the type checker's budget.
    @ViewBuilder private func turnSummaryBand(_ stat: TurnDiffStat?) -> some View {
        if !showsQuestionCard, let stat {
            Button {
                sheet = .changes(turnId: stat.turnId)
            } label: {
                TurnSummaryBand(stat: stat)
            }
            .buttonStyle(.plain)
            .accessibilityHint(String(localized: "打开本轮变更"))
            // Arrives from below at a turn's end; leaves by fading only, so
            // a send's own upward motion is the one movement on screen
            // (pp 2026-12-06).
            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                    removal: .opacity))
            .traceChatLayout("turn-summary-band")
        }
    }

    private func composerDockArea(maximumEditorHeight: CGFloat,
                                  maximumCardHeight: CGFloat) -> some View {
        // Bottom-up (notice redesign v1): composer (or its read-only stand-in)
        // → the composer's single notice → approval dock → paused-queue
        // banner; the bottom toast / Diff pill float above all of it in the
        // transcript's bottom overlay. Every leaf below reads its own state;
        // this body only adds reads of `session.metadata` it already had.
        VStack(spacing: 0) {
            SendQueueBanner(model: model)
                .traceChatLayout("send-queue-banner")
            // The SubAgent entry is no longer a dock row: it moved to the
            // navigation bar as its own circular item (pp 2026-11-18,
            // `SubAgentToolbarButton`), so the composer keeps every point of
            // vertical space the dock used to give the capsule.
            SessionInteractionDock(chat: model,
                onShowAll: { expandedNoticeID = $0; sheet = .notices },
                maximumCardHeight: maximumCardHeight)
                .traceChatLayout("interaction-dock")
            if !showsQuestionCard {
                composerNoticeSlot
                    .traceChatLayout("input-notice")
                    .transition(.opacity)
                composerInput(maximumEditorHeight: maximumEditorHeight)
                    // The official question card replaces the composer while it
                    // is up (pp 2026-11-20); the card slides in from below.
                    .transition(.opacity)
            }
        }
        // Command / model-switch success → the bottom toast. A leaf, so the
        // page body never observes the feedback fields.
        .background { CommandFeedbackToastBridge(model: model, store: toasts) }
        .animation(.smooth(duration: 0.32), value: showsQuestionCard)
        // The band itself lives in the timeline's bottom overlay, but its
        // entry animation is armed here: disarm the first 1.2 s so a session
        // open places the rebuilt band without a pop; a live turn-end after
        // that keeps the easeInOut(0.15) entry.
        .task {
            guard !turnBandAnimationArmed else { return }
            try? await Task.sleep(for: .seconds(1.2))
            turnBandAnimationArmed = true
        }
        .frame(maxWidth: ChatControlMetrics.maximumContentWidth).frame(maxWidth: .infinity)
        // Native safe-area layout owns both the visible scroll
        // region and the dock's space; do not add a second margin.
    }

    /// The composer's single notice (notice redesign v1 §④): every toast-store
    /// source plus the device-offline fact, by the spec's priority. Retry and
    /// dismissal are the old top toasts' code, unchanged. With
    /// `InputNoticeSlot.enabled` off it draws the old paged `ChatErrorToasts`
    /// here instead.
    private var composerNoticeSlot: some View {
        ChatToastNoticeSlot(store: toasts, isRetrying: session.isLoading,
            onRetry: { _ in await session.refresh() },
            extra: connectionFacts,
            onDismiss: { source in
                // A closed notification is one-shot for this open
                // episode: record the acknowledgement so the same
                // notice cannot replay on the next visit. A later
                // episode at the same id (after it resolves and
                // re-opens) surfaces again.
                guard let notification = toasts.notification(for: source) else { return }
                session.acknowledgeNotification(noticeId: notification.id)
            },
            horizontalInset: controls.horizontalInset(expanded: false))
    }

    /// Deterministic connection facts, shown as the composer's hairline
    /// capsules; the header subtitle keeps only runtime states.
    private var connectionFacts: [InputNotice] {
        var facts: [InputNotice] = []
        if session.network.availability == .offline || session.connection == .offline {
            facts.append(InputNoticeSources.networkOffline)
        }
        if session.metadata?.connectorStatus == .offline {
            facts.append(InputNoticeSources.deviceOffline(deviceName: deviceName))
        }
        return facts
    }

    /// What stands in for the composer (notice redesign v1 §⑤). A session
    /// driven elsewhere always gets the read-only bar: it is the only
    /// successor of the removed takeover pill, and its 「接管」 still opens
    /// `SessionTakeoverConfirmation`. The archived stand-in is new behaviour
    /// and follows `InputNoticeSlot.enabled`; the bar as a whole follows
    /// `ReadOnlyReplacementBar.enabled` (off restores the plain composer).
    private var composerReplacement: ComposerReplacementKind? {
        guard ReadOnlyReplacementBarSettings.isEnabled else { return nil }
        let archived = InputNoticeSlotSettings.enabled && (session.metadata?.archived ?? false)
        return ComposerReplacementKind.resolve(archived: archived, takeover: session.metadata?.takeover)
    }

    /// The composer or its read-only stand-in. Its own method: the composer's
    /// initializer inline in `composerDockArea` is past the type checker's
    /// budget. The composer itself (send / stop-on-sync) is unchanged.
    @ViewBuilder private func composerInput(maximumEditorHeight: CGFloat) -> some View {
        if let replacement = composerReplacement {
            ComposerReadOnlyBar(kind: replacement, canTakeOver: model.canChangeTakeover,
                onTakeOver: { pendingTakeover = true },
                cornerRadius: controls.collapsedCornerRadius, minHeight: controls.collapsedHeight)
                .padding(.horizontal, controls.horizontalInset(expanded: false))
                .padding(.top, controls.topMargin)
                .padding(.bottom, controls.bottomMargin(expanded: false))
                .traceChatLayout("composer-read-only")
        } else {
            ChatComposerDock(draft: session.composer, settings: model.settings,
                maximumEditorHeight: maximumEditorHeight, controls: controls,
                editor: composerEditor, showsCommandMenu: $showsCommandMenu,
                canSend: session.canSend, canAttach: model.canAttach,
                attachmentDelivery: model.attachmentDelivery,
                // The last loaded catalog keeps the rows tappable through a
                // transient stale window (background → foreground); applying
                // still fails closed if the runtime is not fresh.
                canSelectModel: session.runtime.allows("catalog.model")
                    || !model.settings.catalog.models.isEmpty,
                canSelectPermission: session.runtime.allows("catalog.permission")
                    || !model.settings.catalog.permissions.isEmpty,
                isStreaming: model.isComposerStreaming, canStop: session.runtime.permitsInterruptAttempt(),
                // Opening no longer counts as busy: the key keeps its look and
                // a send tapped meanwhile is held until the page is ready
                // (cold-launch orange flash, b1982, pp 2026-12-04).
                isBusy: model.isWorking, isOpening: !model.isOpeningReady,
                placeholder: composerPlaceholder,
                isLoadingSettings: model.isLoadingSettings,
                settingsError: model.settingsError, sessionChat: model,
                // A defaulted parameter is not part of a function's type: the
                // two-argument `send` cannot stand in for `(String) async -> Void`.
                onSend: { await model.send($0) }, onStop: model.interrupt, onLoadSettings: model.loadSettings,
                onApplySettings: model.applySettings, applyError: { model.settingsError },
                onDraftChange: { model.repository.draftDidChange(sessionID: model.session.id) },
                canQueueSend: model.canQueueSend, canSteerSend: model.canSteerSend,
                queueEnqueueTick: model.queueEnqueueTick,
                onQueueSend: { await model.enqueueComposer() },
                onSteerSend: { await model.steerComposer() },
                onOpenAnimationLab: { sheet = .animationLab })
                .traceChatLayout("composer-dock")
                // Diagnostic-only: which page input holds the composer busy.
                .onChange(of: "\(model.isWorking)|\(model.isOpeningReady)", initial: true) { _, _ in
                    composerBusyDiagnostics.record("composer.busy", source: "page", [
                        "isWorking": ComposerDiagnosticsProbe.flag(model.isWorking),
                        "isOpeningReady": ComposerDiagnosticsProbe.flag(model.isOpeningReady),
                        "mount": pageMountToken,
                    ])
                }
                // A composer-area notice routed by `NoticeRouter`
                // (`.inputNotice`: a rejected attachment) lands in this page's
                // notice slot instead of an alert.
                .environment(\.inputNoticePoster, InputNoticePoster { [toasts] title, detail in
                    toasts.update(source: "attachment",
                                  failure: V2ClientFailure(kind: .rejected, message: detail ?? ""),
                                  title: title, force: true)
                })
        }
    }

    /// A blocking questionnaire is on screen: the official card takes the
    /// composer's place instead of stacking above it.
    private var showsQuestionCard: Bool {
        session.notices.notices.contains {
            $0.blocks(session.id) && $0.form != nil
        }
    }

    /// The sheet bodies live in their own method: the same switch inline in the
    /// modifier chain is what timed the type checker out (adding the queue's
    /// task call above it tipped the enclosing chain over its budget).
    @ViewBuilder private func sheetContent(for destination: SessionSheet) -> some View {
        switch destination {
        case .notices: SessionNoticesSheet(model: model, initialNoticeID: expandedNoticeID)
        case .details: SessionDetailsSheet(chat: model, service: detailService)
        case .contextUsage: ContextUsageSheet(chat: model, sessionID: session.id)
        case .outline: ConversationOutlineSheet(chat: model, jump: outlineJump)
        case .changes(let turnId): SessionChangesSheet(chat: model, turnId: turnId)
        case .animationLab: AnimationLabView()
        case .subagents(let cardID, let fromCapsule):
            SubAgentPanelSheet(chat: model, deviceName: deviceName, fallbackRuntimeName: fallbackRuntimeName,
                initialCardID: cardID, opensFromCapsule: fromCapsule, onFile: openFile,
                onAttachment: openAttachment, onOpenLink: openBodyLink)
        case .files:
            if let meta = session.metadata, let cwd = meta.cwd {
                WorkspaceFilesSheet(connectorId: meta.connectorId,
                    deviceName: deviceName ?? meta.connectorId,
                    workspace: V2DeviceWorkspace(path: cwd, name: String(localized: "会话文件"), sessionCount: 1, lastActiveAt: nil),
                    service: fileService, session: session)
            }
        case .preview(let reference, let root):
            if let meta = session.metadata {
                WorkspaceFilePreviewSheet(connectorId: meta.connectorId, root: root ?? meta.cwd ?? ".", path: reference.path,
                    service: fileService, session: session, location: reference)
            }
        case .attachmentImage(let file, let image, let tappedAt, let localData):
            AttachmentImageViewerSheet(file: file, initialImage: image, tappedAt: tappedAt, loader: imageLoader, localData: localData)
        }
    }
    @State private var toasts = ChatToastStore()
    /// The transcript's rendering mode (pp 2026-10-29): `.steps` (UI 分步)
    /// renders the step-group live row, `.merged` (UI 合并) merges thinking and
    /// tool calls. Both run on the collection engine; only the row presentation
    /// differs.
    @AppStorage(TimelineRenderModeSwitch.key)
    private var renderModeRaw = TimelineRenderMode.steps.rawValue
    @AppStorage(ComposerDeliverySetting.storageKey)
    private var deliveryRaw = ComposerDeliverySetting.defaultValue.rawValue
    private var renderMode: TimelineRenderMode {
        TimelineRenderMode(rawValue: renderModeRaw) ?? .steps
    }
    private var delivery: ComposerDelivery {
        ComposerDeliverySetting.resolve(deliveryRaw)
    }
    /// The notification-type notices this page should surface as toasts: open
    /// notifications whose identity the user has not already acknowledged. The
    /// acknowledgement record lives on the session (and its archive), so a
    /// notice closed once does not replay on the next visit.
    private var pendingNotifications: [ChatNotification] {
        ChatNotification.pending(in: session.notices.notices, acknowledged: session.acknowledgedNotifications)
    }
    @State private var pendingTakeover: Bool?
    /// Seeded from the model: a page rebuilt after its tab parked must render
    /// at once instead of replaying the drawer's 120 ms settle delay.
    @State private var hasStartedLoading: Bool
    /// b1923 pacing (see `init`): when the drawer tap that opened this page
    /// happened, whether the in-memory transcript waits one display frame, and
    /// whether a cold open fades its content in.
    @State private var openPacing: SessionOpenPacingPlan
    @State private var contentRevealed: Bool
    @State private var composerEditor = ComposerEditorController()
    @State private var showsCommandMenu = false
    /// The timeline's measured frame: its top is the navigation bar and its
    /// bottom is the composer bar, so its height is exactly the room the
    /// command card may use. Device diagnostics pinned these numbers
    /// (113→414 with the keyboard up, 113→758 down); deriving the card from
    /// safe-area arithmetic instead mixed two coordinate spaces and put the
    /// card under the composer (pp 2026-11-15).
    @State private var panelBaseTop: CGFloat?
    @State private var panelBaseBottom: CGFloat?
    @ScaledMetric(relativeTo: .body) private var bodyLineHeight: CGFloat = 22

    init(model: SessionChatModel, services: V2ClientServices, deviceName: String?,
         fallbackTitle: String? = nil, fallbackRuntimeName: String? = nil,
         paneRole: ChatPaneRole = .chat,
         onMenu: @escaping () -> Void,
         showsMenuButton: Bool = true,
         onTogglePinned: @escaping (Bool) -> Void) {
        self.model = model
        sessionIdentity = model.session
        // A session already in memory mounts its transcript on the tap, under
        // the closing drawer, the way the official app shows the conversation
        // during the slide. Waiting for the settle (+120 ms) is what left a
        // blank page after the drawer closed (pp 2026-12-02). Cold opens
        // still wait: their content is a network read away anyway.
        // b1923: a drawer tap's frame only commits the drawer's close and the
        // page chrome; the cached transcript mounts on the next display frame,
        // while the card already slides in the render server. Device probe
        // (b1922): mounting in the tap frame held it 183–221 ms (worstAt=0).
        // Cold opens fade their content in like the official app (screen
        // recording 2026-12-02: opacity only, ease-out ≈ 0.22 s); content
        // already in memory never fades. Kill switch: SessionOpenDeferral.enabled.
        let pacingEnabled = SessionOpenDeferral.isEnabled
        let mountsNow = model.hasCompletedOpening || model.opensFromCachedSnapshot
        let tapAt = SessionOpenDeferral.consumeDrawerOpen(model.session.id)
        // `State` keeps the first initializer's values for this page's
        // identity; a later re-init (which finds the tap mark consumed)
        // cannot turn the deferral off under the pending mount.
        let pacing = SessionOpenPacingPlan(
            drawerTapAt: tapAt, pageInitAt: SessionOpenDeferral.now(),
            deferredMount: pacingEnabled && mountsNow && tapAt != nil,
            fadesInContent: pacingEnabled && !mountsNow)
        _openPacing = State(initialValue: pacing)
        _hasStartedLoading = State(initialValue: mountsNow && !pacing.deferredMount)
        _contentRevealed = State(initialValue: !pacing.fadesInContent)
        self.deviceName = deviceName
        self.fallbackTitle = fallbackTitle
        self.fallbackRuntimeName = fallbackRuntimeName
        self.paneRole = paneRole
        fileService = services.workspaceFiles; detailService = services.sessionDetail
        imageLoader = services.attachmentImageLoader
        self.onMenu = onMenu
        self.showsMenuButton = showsMenuButton
        self.onTogglePinned = onTogglePinned
    }
    /// The collection engine's composer keeps the official Code measurements
    /// in both rendering modes; the mode only changes the transcript rows.
    private var composerProfile: ComposerMetricsProfile {
        .code
    }
    private var controls: ChatControlMetrics {
        .init(bodyLineHeight: bodyLineHeight, profile: composerProfile,
              keyboardVisible: keyboardOnScreen)
    }
    /// Default hint or mid-turn queue hint. (A session driven elsewhere shows
    /// the read-only stand-in instead of the composer.)
    private var composerPlaceholder: String {
        if model.isComposerStreaming,
           session.composer.isFocused, !session.composer.hasSendableContent {
            // The hint must match what this tap will actually do: steering
            // needs the running status, and anything else falls back to the
            // queue.
            return delivery == .steer && model.canSteerSend
                ? String(localized: "发送将引导当前任务")
                : String(localized: "排队至本轮结束后")
        }
        // Official wording: a fresh session invites typing, a session with
        // history replies to the agent by name.
        if !model.timeline.rows.isEmpty || !session.pendingMessages.isEmpty {
            return String(localized: "回复 \(model.agentName) 或长按说话")
        }
        return String(localized: "输入或长按说话")
    }
    private var session: V2SessionModel { model.session }
    // Sidebar motion changes the containing card, not the session. Observable
    // model changes and real size/environment changes still update this subtree.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionIdentity === rhs.sessionIdentity && lhs.deviceName == rhs.deviceName
            && lhs.fallbackTitle == rhs.fallbackTitle && lhs.fallbackRuntimeName == rhs.fallbackRuntimeName
            && lhs.paneRole == rhs.paneRole
    }
    var body: some View {
        GeometryReader { geometry in
            pageContent(geometry: geometry)
                // The send flight's copy lives above the page chrome; its
                // rectangles are in window coordinates, which the overlay
                // converts with this view's global origin.
                .overlay { SendFlightOverlay(controller: model.sendFlight) }
                // The page's real frame decides how far a question card may
                // grow: its top is the navigation safe area, its bottom is
                // the keyboard (SwiftUI may shrink the frame itself or only
                // report the inset — the keyboard frame fills the second
                // case).
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if pageFrame != frame { pageFrame = frame }
                }
                .onChange(of: keyboardTop) { _, _ in
                    recordQuestionCardDock(geometry)
                }
        }
        .modifier(ChatPageToolbar(title: session.metadata?.title ?? fallbackTitle ?? String(localized: "会话"),
            subtitle: SessionHeaderSubtitle.text(metadata: session.metadata, deviceName: deviceName,
                fallbackRuntimeName: fallbackRuntimeName),
            status: model.headerStatus, alignsTitleLeading: true, onMenu: onMenu,
            showsMenuButton: showsMenuButton))
        // [E] R21 chrome-verify.md — on iOS 26 the official session page sets
        // only `.toolbarBackgroundVisibility(.automatic)` and never paints a
        // `toolbarBackground` colour; the visible colour + page background is
        // the pre-iOS-26 fallback. Automatic keeps the bar transparent so the
        // system's soft scroll-edge effect blurs the rows underneath (the
        // official device screenshots show body text through the bar).
        .toolbarBackgroundVisibility(.automatic, for: .navigationBar)
        .toolbar { trailingToolbar }
        .modifier(SessionTakeoverConfirmation(pending: $pendingTakeover, isDsh: model.isDsh) { enabled in
            model.error = nil
            if !(await model.setTakeover(enabled)), let error = model.takeoverError { model.error = error }
        })
        // The cue is driven by authoritative turn endings, not by the running
        // flag's edge: an optimistic turn end (an accepted interrupt before
        // its facts land) and any status no live read confirmed can no longer
        // announce a completion the user never saw.
        .completionFeedback(trigger: session.runtime.authoritativeTurnEnds,
            sessionID: session.id,
            revealPending: { model.revealPending },
            diagnostic: {
                // `fresh`/`status`/`openingReady` separate a late model update
                // from a delayed view render: the cue only fires when the
                // counter changes, and this line lands with that change
                // (b1287 probe for the ~1 s post-turn footer delay).
                ["stopRequested": session.runtime.stopRequested ? "1" : "0",
                 "predictedIdle": session.runtime.predictedIdle ? "1" : "0",
                 "lastTurnEndWasStop": session.runtime.lastTurnEndWasStop ? "1" : "0",
                 "turnEnds": String(session.runtime.authoritativeTurnEnds),
                 "fresh": session.runtime.isFresh ? "1" : "0",
                 "status": String(describing: session.runtime.state?.status),
                 "openingReady": model.isOpeningReady ? "1" : "0"]
            }) { previous, current in
            current > previous && CompletionCue.allows(
                isOpeningReady: model.isOpeningReady,
                isFresh: session.runtime.isFresh,
                isIdle: session.runtime.state?.status == .idle,
                lastTurnEndWasStop: session.runtime.lastTurnEndWasStop,
                stopRequested: session.runtime.stopRequested,
                predictedIdle: session.runtime.predictedIdle)
        }
        // A turn that ended while this tab was hidden never played the
        // completion cue above (that cue is gated on visibility). Arm a light
        // cue for the end of the replay the reader actually watches after
        // coming back; a turn that ended while visible is the completion
        // cue's job, so this one stays silent (no double buzz).
        .onChange(of: session.runtime.authoritativeTurnEnds) { _, _ in
            // Hidden: remember the missed completion for the replay's end.
            // Visible: that turn's own cue is the completion cue above, and a
            // stale hidden flag must not fire on a later live stream.
            replayCueArmed = !shellTabVisible
        }
        .onChange(of: model.revealPending) { was, pending in
            guard was, !pending, replayCueArmed else { return }
            replayCueArmed = false
            // Live state, not `@Environment(\.scenePhase)`: the environment
            // value re-ran this whole page on every background/foreground
            // phase change (2026-12-06 foreground stall).
            guard UIApplication.shared.applicationState == .active, shellTabVisible, !shellTabTransitioning,
                  !(drawerMotion?.currentIsTransitioning ?? false),
                  HapticGate.statusAllowed() else { return }
            replayCueTick &+= 1
        }
        .sensoryFeedback(.impact(weight: .light, intensity: 0.8), trigger: replayCueTick)
        // Context usage is asked for, not derived: once when the page opens,
        // again on every authoritative turn ending, and on a capability or
        // selection change. Kept in an extension so this `body` expression
        // stays inside the type checker's budget (same reason as the
        // extracted toolbar and status overlay).
        .contextUsageRefresh(
            model: model,
            sessionID: session.id,
            turnEnds: session.runtime.authoritativeTurnEnds,
            capabilities: session.runtime.capabilities,
            selections: session.runtime.state?.selections)
        .modifier(SessionOpenPacing(
            sessionID: session.id, plan: openPacing,
            contentReady: !model.timeline.rows.isEmpty || model.isOpeningReady,
            hasStartedLoading: $hasStartedLoading, contentRevealed: $contentRevealed))
        .sidebarDrawerSettledTask(id: hasStartedLoading) { settled in
            guard !hasStartedLoading, settled else { return }
            // Show feedback immediately, but let the drawer's completed
            // animation and the selection's final layout leave the main thread.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !Task.isCancelled else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { hasStartedLoading = true }
        }
        .task(id: hasStartedLoading) {
            guard hasStartedLoading else { return }
            // The first visit opens the session and repairs queued uploads;
            // returning from another tab only re-attaches the UI (no network
            // re-open, no sync wait). Recovering a queue restored from disk
            // finishes any attachment upload the last page left in flight.
            await model.completeOpeningOnce()
            guard !Task.isCancelled else { return }
            // The observer lives with the model, not with this task: SwiftUI
            // cancels the task when the tab is hidden, and the repository
            // closes the session socket when its last observer leaves
            // (`V2SessionRepository.observe`).
            model.startLiveRun(sessionID: session.id)
        }
        .sheet(item: $sheet) { destination in
            sheetContent(for: destination)
        }
        // Window-wide keyboard state, tracked for the outline freeze: a hide
        // is only over at did-hide, so the animating frame that still carries
        // the keyboard height cannot be mistaken for the resting bottom.
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { note in
            recordKeyboardNotification("willShow", note: note)
            windowKeyboardVisible = true
            keyboardTop = Self.keyboardTop(in: note)
            // A 0-duration show is a transient UIKit notification inside a
            // dismissal (the b1673 probe caught three per dismissal); toggling
            // the composer's tab-bar gap on each made the list inset flap
            // 68 ↔ 60 several times in 150 ms.
            if Self.keyboardAnimationDuration(note) > 0 {
                withAnimation(.easeOut(duration: Self.keyboardAnimationDuration(note))) {
                    keyboardOnScreen = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { note in
            // A hide while the composer still owns focus is the keyboard
            // dismissing itself; record the pane that saw it.
            recordKeyboardNotification("willHide", note: note)
            if session.composer.isFocused {
                ClientDiagnosticsLog.shared.record(
                    kind: "composer.keyboard.hide_focused",
                    sessionID: session.id,
                    detail: ["pane": paneRole.rawValue],
                    dedupe: false)
            }
            if Self.keyboardAnimationDuration(note) > 0 {
                withAnimation(.easeOut(duration: Self.keyboardAnimationDuration(note))) {
                    keyboardOnScreen = false
                }
            }
        }
        // The keyboard can change frame without a fresh show (language
        // switch, candidate bar); the card's cap follows its top edge.
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            keyboardTop = Self.keyboardTop(in: note)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardDidHideNotification)) { _ in
            windowKeyboardVisible = false
            keyboardOnScreen = false
            keyboardTop = nil
            if !isOutlineSheetPresented { outlineKeyboardInsetFreeze = false }
        }
#if AA_TIMELINE_PROBE
        .overlay {
            DiagnosticsHUD(context: diagnosticsContext,
                           isVisible: $diagnosticsHUDVisible)
        }
#endif
        .environment(\.openURL, OpenURLAction { url in
            switch ChatLinkRoute.route(url) {
            case .file(let reference):
                if session.isValid { sheet = .preview(reference) }
                return .handled
            case .system:
                return .systemAction
            case .ignore:
                return .discarded
            }
        })
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { _, url in if url == nil { cleanPreview() } }
        .onAppear { setPageVisible(shellTabVisible) }
        .onChange(of: shellTabVisible) { _, visible in setPageVisible(visible) }
        .onChange(of: session.composer.isFocused) { _, focused in
            recordComposerFocus(focused)
        }
        .onDisappear { setPageVisible(false) }
        .onChange(of: session.failure, initial: true) { _, failure in
            toasts.update(source: "session", failure: failure, canRetry: failure?.kind != .authentication)
        }
        .onChange(of: model.error, initial: true) { _, message in
            toasts.update(source: "operation", failure: message.map { V2ClientFailure(kind: .rejected, message: $0) })
        }
        // Refused sends re-open their explanation even when the copy is
        // identical to a toast the user already dismissed; the value channel
        // above cannot see a repeated tap, this tick can.
        .onChange(of: model.blockedSendTick) { _, _ in
            guard let message = model.error else { return }
            toasts.update(source: "operation", failure: V2ClientFailure(kind: .rejected, message: message), force: true)
        }
        .onChange(of: model.commandFailure) { _, feedback in
            // Each command failure is new, even when its text repeats a dismissed one.
            toasts.update(source: "command", failure: nil)
            toasts.update(source: "command", failure: feedback.map { V2ClientFailure(kind: .rejected, message: $0.message ?? "") }, title: feedback?.title)
        }
        .onChange(of: model.openingError, initial: true) { _, message in
            toasts.update(source: "opening", failure: message.map { V2ClientFailure(kind: .unavailable, message: $0) })
        }
        // The runtime's durable error, disclosed as its own notice. The field
        // outlives any single view, so this refires on every state read; the
        // store pins a dismissal to the event it acknowledged (the error code
        // plus its params), so the same incident cannot revive on reconnect
        // while a changed payload re-opens the notice.
        .onChange(of: ChatRuntimeErrorNotice.make(for: session.runtime.state?.error), initial: true) { _, notice in
            toasts.update(source: "runtime", notice: notice)
        }
        // The self-heal acknowledgement: the client rebuilt the session's data
        // from a snapshot because the incremental recovery could not be
        // applied. Its own source, so it never masks or inherits the session
        // failure it resolves. The disclosure is one-shot: once pushed to the
        // toast store it is cleared on the model (and the repository entry
        // behind it), so re-entering the session page cannot replay a notice
        // already shown; a later rebuild publishes a fresh, higher-numbered
        // payload that re-opens a dismissed toast instead of staying silent.
        // Only a non-nil notice is forwarded: clearing the field drives a
        // second change, and the store's `update(failure: nil)` would tear the
        // just-shown toast down again.
        .onChange(of: session.recoveryNotice, initial: true) { _, notice in
            guard let notice else { return }
            toasts.update(source: "sync-recovery",
                          failure: V2ClientFailure(kind: .transient, message: notice.message),
                          title: notice.title)
            session.clearRecoveryNotice()
        }
        // Notification-type notices ("切换已延后") float as top toasts instead of
        // seating in the timeline; the timeline's own renderers exclude them.
        // `pendingNotifications`
        // is pre-filtered by the session's durable per-episode acknowledgements,
        // so a notice the user already closed in this open episode does not come
        // back on the next page visit; reconciling the store against the same
        // set also withdraws a toast whose notice has left its open episode.
        .onChange(of: pendingNotifications, initial: true) { _, notifications in
            toasts.reconcileNotifications(notifications)
        }
    }

    private var contextSlotLabel: String {
        showsContextRing ? String(localized: "上下文窗口") : String(localized: "文件管理")
    }

    private var contextSlotAccessibilityValue: String {
        guard let usage = model.displayedContextUsage else { return "" }
        return ContextUsageRing.accessibilityValue(usage)
    }

    /// Split out of `body` on purpose: the page expression sits at the type
    /// checker's budget (see `showsEmptyState`), and the toolbar slot's
    /// ring/folder morph pushed the enclosing builder closure past it in CI.
    @ToolbarContentBuilder
    private var trailingToolbar: some ToolbarContent {
        // The SubAgent entry sits in the bar's trailing cluster but must read
        // as its own circle, like the sidebar button on the leading side.
        // iOS 26 merges every trailing item — separate `ToolbarItem`s and
        // groups alike — into one shared glass background (b1321 on device,
        // pp 2026-11-18), so this item opts out of that background and draws
        // its own system-glass circle; the ring and overflow menu keep the
        // shared pill they had. Visibility reads the projection's active-card
        // sidecar only — the one signal that changes when a card is
        // dispatched or settles — so a streamed token never rebuilds the
        // page's toolbar; the button's own leaf still reads the window for
        // its failure tint.
        if !model.session.activeAgentCards.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                SubAgentToolbarSlot(model: model) { id in
                    sheet = .subagents(id, fromCapsule: true)
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            // The folder is the placeholder occupant of the ring's slot:
            // before any context reading exists it opens the file manager;
            // once a reading lands it morphs into the ring (scale + fade)
            // and the folder entry slides into the overflow menu — the
            // official toolbar's ring position, without a dead grey ring.
            Button(action: trailingSlotAction) {
                ZStack {
                    if let usage = model.displayedContextUsage {
                        ContextUsageRing(usage: usage)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    } else {
                        AppSymbol("folder")
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .animation(.smooth(duration: 0.28), value: showsContextRing)
            }
            .accessibilityLabel(contextSlotLabel)
            .accessibilityValue(contextSlotAccessibilityValue)
            .disabled(!showsContextRing && session.metadata?.cwd?.isEmpty != false)
            Menu {
                // Pin sits alone above a rule: it changes the session's place
                // in the sidebar, while everything below opens a panel or
                // copies an id (pp 2026-11-19).
                Button {
                    onTogglePinned(!(session.metadata?.pinned ?? false))
                } label: {
                    Self.menuLabel(
                        session.metadata?.pinned == true
                            ? String(localized: "取消置顶")
                            : String(localized: "置顶"),
                        icon: "anthropicon.pin")
                }
                Divider()
                if showsContextRing {
                    Button { sheet = .files } label: {
                        Self.menuLabel(String(localized: "文件管理"),
                                       icon: "anthropicon.folder")
                    }
                    .disabled(session.metadata?.cwd?.isEmpty != false)
                }
                Button { sheet = .outline } label: {
                    Self.menuLabel(String(localized: "对话大纲"),
                                   icon: "anthropicon.listBullet")
                }
                Button { sheet = .details } label: {
                    Self.menuLabel(String(localized: "会话详情与导出"),
                                   icon: "anthropicon.info")
                }
                Button {
                    UIPasteboard.general.string = session.id
                    // Every copy plays a haptic: the toast brings its light
                    // impact; with no slot (or `BottomToast.enabled` NO) fall
                    // back to `.selection`, as the message copy buttons do.
                    // Imperative, so the page body holds no extra state.
                    if !BottomToastCenter.shared.post(.sessionIDCopied) {
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                } label: {
                    Self.menuLabel(String(localized: "复制会话 ID"),
                                   icon: "anthropicon.copy")
                }
#if AA_TIMELINE_PROBE
                Divider()
                Button(String(localized: "诊断浮窗"), systemImage: "waveform.path.ecg") {
                    diagnosticsHUDVisible.toggle()
                }
#endif
            } label: {
                // Official overflow dots (pp 2026-11-20). The vector is
                // ink-tight at 9.68x2.18, so 15 pt draws the same 15x3 pt of
                // ink the 20 pt Lucide ellipsis did.
                AppSymbol("anthropicon.dotsHorizontal", size: 15)
            }
            .accessibilityLabel(String(localized: "会话菜单"))
        }
    }

    /// One overflow-menu row. The official menu draws Anthropicon artwork at
    /// the system menu scale, smaller than this page's 20 pt row icons; the
    /// system-image rows keep their own sizing.
    private static func menuLabel(_ title: String, icon: String) -> some View {
        Label(title, menuSymbol: icon)
    }

    private var openingMask: some View {
        ZStack {
            Color(uiColor: CodePageTheme.pageBackgroundUIColor)
            if let error = model.openingError, !model.timeline.hasPresentedSnapshot {
                // A first open that fails is the app-wide full-screen empty
                // state (notice redesign v1 §⑦), not a bare line of text.
                FullScreenEmptyState(
                    icon: "anthropicon.warning",
                    title: String(localized: "无法打开会话"),
                    message: error,
                    onRetry: { Task { await model.prepareOpening() } })
            } else {
                ProgressView().progressViewStyle(.circular)
                    .accessibilityLabel(String(localized: "正在加载会话"))
                    .padding(24).frame(maxWidth: 320)
            }
        }
        .transition(.identity)
    }

    private func openFile(_ path: String) {
        guard session.isValid, !path.isEmpty else { return }
        sheet = .preview(SessionFileReference.parse(path))
    }

    /// The Code rows draw body text in UIKit views, so their link taps never
    /// reach the SwiftUI `openURL` action above. Returning false lets the text
    /// view open the URL through the system — the same meaning as
    /// `.systemAction` on the SwiftUI path.
    private func openBodyLink(_ url: URL) -> Bool {
        switch ChatLinkRoute.route(url) {
        case .file(let reference):
            if session.isValid { sheet = .preview(reference) }
            return true
        case .system:
            return false
        case .ignore:
            return true
        }
    }

    private func openAttachment(_ file: V2AttachmentContent, thumbnail: UIImage?) {
        if file.readsFromDevice, let path = file.devicePath { sheet = .preview(SessionFileReference(path: path), root: file.root); return }
        // Images with a local original in hand — an optimistic send still in
        // flight, or a message waiting in the queue — open the instant viewer
        // straight on those bytes: no `openUrl` exists until the upload binds a
        // server id, so the network path below would 404. The loader is skipped
        // for this sheet.
        if let local = session.localImageRoute(for: file) {
            let initial = thumbnail ?? UIImage(data: local)
            sheet = .attachmentImage(file, image: initial, tappedAt: Date(), localData: local)
            return
        }
        // Images on the raw byte route open the instant viewer: it presents on
        // the thumbnail already in hand (the bubble's decoded image, or the
        // preview bytes the store kept for local sends) while the original
        // loads behind it. Everything else — non-images, and image payloads
        // without an `openUrl` — keeps the existing QuickLook chain unchanged.
        if file.isImage, file.openUrl != nil {
            let initial = thumbnail ?? session.attachmentPreviews.preview(for: file).flatMap { UIImage(data: $0) }
            sheet = .attachmentImage(file, image: initial, tappedAt: Date())
            return
        }
        guard !isDownloading, let fileID = file.fileId else { return }
        isDownloading = true
        model.error = nil
        Task { @MainActor in
            defer { isDownloading = false }
            do {
                let data = try await model.download(fileID)
                guard session.isValid, sheet == nil else { return }
                cleanPreview()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aa-preview-\(UUID().uuidString)", isDirectory: true)
                let name = (file.name ?? String(localized: "Attachment")) as NSString
                let safeName = name.lastPathComponent.isEmpty ? String(localized: "Attachment") : name.lastPathComponent
                let url = directory.appendingPathComponent(safeName)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                previewDirectory = directory; previewURL = url
            } catch { model.error = String(localized: "图片还没准备好，稍后再试；发送完成后即可查看。") }
        }
    }
    private func cleanPreview() {
        if let directory = previewDirectory { try? FileManager.default.removeItem(at: directory) }
        previewDirectory = nil
    }
}

private extension View {
    /// The page's context-usage refresh points. Automatic reads use `summary`;
    /// the sheet upgrades to `full` when it opens.
    func contextUsageRefresh(
        model: SessionChatModel,
        sessionID: String,
        turnEnds: Int,
        capabilities: V2RuntimeCapabilitySnapshot?,
        selections: [V2RuntimeSelectionScope: V2SelectionID?]?
    ) -> some View {
        self
            .task(id: sessionID) {
                await model.refreshContextUsage(sessionID: sessionID)
            }
            .onChange(of: turnEnds) { _, _ in
                Task { await model.refreshContextUsage(sessionID: sessionID) }
            }
            // Capabilities arrive after the page's first frame on a cold open;
            // the initial read can find them missing, so a capability update
            // is a refresh point too (it also gates the ring's visibility).
            .onChange(of: capabilities) { _, _ in
                Task { await model.refreshContextUsage(sessionID: sessionID) }
            }
            // A model switch changes both the live window and the catalog
            // window the estimate falls back to.
            .onChange(of: selections) { _, _ in
                Task { await model.refreshContextUsage(sessionID: sessionID) }
            }
    }
}

/// Command and model-switch success are transient, like the Web/Desktop
/// toast; failures use the composer notice instead. This leaf hands each
/// success to the bottom toast (notice redesign v1 §⑥, one light impact
/// through `HapticGate`) and clears the model field, so the page body never
/// observes it. With `BottomToast.enabled` off (or no slot mounted) the
/// success falls back to a neutral notice in the composer slot for the 4 s
/// the old top toast stayed, so it is never silent.
private struct CommandFeedbackToastBridge: View {
    let model: SessionChatModel
    let store: ChatToastStore

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: model.commandSuccess?.id, initial: true) { _, _ in
                guard let feedback = model.commandSuccess else { return }
                model.commandSuccess = nil
                forward(feedback, source: InputNoticeSources.commandSuccessSource)
            }
            .onChange(of: model.switchFeedback?.id, initial: true) { _, _ in
                guard let feedback = model.switchFeedback else { return }
                model.switchFeedback = nil
                forward(feedback, source: InputNoticeSources.switchSuccessSource)
            }
    }

    private func forward(_ feedback: CommandFeedback, source: String) {
        if BottomToastCenter.shared.post(.commandSucceeded(title: feedback.title, detail: feedback.message)) {
            return
        }
        store.showInfo(source: source, title: feedback.title, message: feedback.message ?? "")
        let store = store
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(BottomToastQueue.textDisplayDuration))
            if store.items.contains(where: { $0.id == source && $0.title == feedback.title }) {
                store.dismiss(source)
            }
        }
    }
}

/// K3 companion for the Code timeline: a tap on empty transcript space
/// resigns the first responder while the keyboard is visible. The visibility
/// lives in this leaf so the page body is never re-evaluated by it; the
/// recognizer cancels no touches and grants simultaneous recognition, so
/// links, row taps and text selection keep working.
private struct TranscriptKeyboardDismiss: ViewModifier {
    let pane: ChatPaneRole
    @State private var keyboardVisible = false

    func body(content: Content) -> some View {
        content
            .keyboardDismissTapGesture(isEnabled: keyboardVisible, pane: pane.rawValue)
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
    }
}

/// b1923: paces a session page's first content (see `SessionChatView.init`).
/// Kept out of the page body's modifier chain for the type checker's budget.
private struct SessionOpenPacingPlan {
    let drawerTapAt: TimeInterval?
    let pageInitAt: TimeInterval
    let deferredMount: Bool
    let fadesInContent: Bool
}

private struct SessionOpenPacing: ViewModifier {
    let sessionID: V2SessionID
    let plan: SessionOpenPacingPlan
    let contentReady: Bool
    @Binding var hasStartedLoading: Bool
    @Binding var contentRevealed: Bool

    func body(content: Content) -> some View {
        content
            .task {
                guard plan.deferredMount, !hasStartedLoading else { return }
                await NextDisplayFrame.wait()
                guard !Task.isCancelled, !hasStartedLoading else { return }
                let mountAt = SessionOpenDeferral.now()
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { hasStartedLoading = true }
                // The frame after the mount carries the transcript's first
                // layout; its end is when the mounted page reached the screen.
                await NextDisplayFrame.wait()
                let shownAt = SessionOpenDeferral.now()
                ClientDiagnosticsLog.shared.record(
                    kind: "session.open.pace", sessionID: sessionID,
                    detail: segments(["path": "cached", "mountAt": mountAt, "shownAt": shownAt]),
                    dedupe: false)
            }
            .onChange(of: contentReady, initial: true) { _, ready in
                if ready && hasStartedLoading { reveal() }
            }
            .onChange(of: hasStartedLoading) { _, started in
                if started && contentReady { reveal() }
            }
            .task(id: hasStartedLoading) {
                // Safety net: a cold open whose content never reports ready
                // (an error page, an empty window) must not stay invisible.
                guard plan.fadesInContent, hasStartedLoading, !contentRevealed else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if !contentRevealed { contentRevealed = true }
            }
    }

    private func reveal() {
        guard !contentRevealed else { return }
        let revealAt = SessionOpenDeferral.now()
        withAnimation(.timingCurve(0.33, 1, 0.68, 1, duration: SessionOpenDeferral.fadeDuration)) {
            contentRevealed = true
        }
        ClientDiagnosticsLog.shared.record(
            kind: "session.open.pace", sessionID: sessionID,
            detail: segments(["path": "cold", "revealAt": revealAt]), dedupe: false)
    }

    /// Millisecond offsets from the drawer tap (or the page's init when the
    /// page opened without one).
    private func segments(_ marks: [String: Any]) -> [String: String] {
        let origin = plan.drawerTapAt ?? plan.pageInitAt
        var detail = ["tap": plan.drawerTapAt == nil ? "0" : "1",
                      "initMs": String(Int(((plan.pageInitAt - origin) * 1000).rounded()))]
        for (key, value) in marks {
            if let time = value as? TimeInterval {
                detail[key.replacingOccurrences(of: "At", with: "Ms")] =
                    String(Int(((time - origin) * 1000).rounded()))
            } else {
                detail[key] = "\(value)"
            }
        }
        return detail
    }
}

/// Suspends until the next display refresh. The tap's transaction (the
/// drawer's render-server spring) has been committed by then, so work
/// started after it no longer holds the tap's own frame.
@MainActor
private final class NextDisplayFrame: NSObject {
    private var continuation: CheckedContinuation<Void, Never>?
    private var link: CADisplayLink?

    static func wait() async {
        await withCheckedContinuation { continuation in
            NextDisplayFrame(continuation).start()
        }
    }

    private init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    private func start() {
        // The display link retains its target until `invalidate`.
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        link.invalidate()
        self.link = nil
        continuation?.resume()
        continuation = nil
    }
}
