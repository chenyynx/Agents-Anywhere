import SwiftUI

// MARK: - Notice router
//
// Rule ⑨ of the notice redesign: a system alert only confirms an
// irreversible step. Every other error or result goes through this adapter,
// tagged with the zone it lives in:
// - `.toast` → the bottom toast (`BottomToastCenter`, a text case, drawn by
//   a slot this modifier mounts over its own content). The toast plays its
//   own light impact; the router adds none. The old alert (with its popup
//   haptic) comes back when `BottomToast.enabled` is NO, when the notice
//   offers an action a toast cannot hold, or when the slot is scrolled out
//   of view.
// - `.inputNotice` → the composer's InputNotice slot when a chat page has
//   mounted it around this view (`\.inputNoticePoster`) and
//   `InputNoticeSlot.enabled`; the old alert otherwise. The slot plays the
//   notice's warning.
// - `.danger`, `.emptyState`, `.silent`: unchanged for now (see `route`).

/// The zone a notice belongs to once the redesign lands.
enum NoticeKind: Equatable {
    /// Operation-result feedback → bottom toast slot (zone ⑥).
    case toast
    /// Composer-area error → single-slot InputNotice (zone ④).
    case inputNotice
    /// In-place load failure → danger card (zone ②).
    case danger
    /// Whole-page failure → generic empty state (zone ⑦).
    case emptyState
    /// Self-healing or superseded → diagnostics log only (zone ⑧).
    case silent
}

enum NoticeTone: Equatable {
    case failure
    case success
}

/// The notice's one action besides dismissing it.
struct NoticeAction {
    let title: String
    var role: ButtonRole?
    let run: () -> Void

    init(_ title: String, role: ButtonRole? = nil, run: @escaping () -> Void) {
        self.title = title
        self.role = role
        self.run = run
    }
}

extension NoticeAction {
    /// Opens this app's page in the Settings app (local network access).
    static var openSettings: NoticeAction {
        NoticeAction(String(localized: "Open Settings")) {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }
}

struct RoutedNotice {
    var kind: NoticeKind
    var tone: NoticeTone
    var title: String
    var detail: String?
    var action: NoticeAction?
    /// The dismiss button's label, kept per call site so wording does not move.
    var dismissTitle: String

    init(_ kind: NoticeKind, tone: NoticeTone = .failure, title: String, detail: String? = nil,
         action: NoticeAction? = nil, dismissTitle: String = String(localized: "好")) {
        self.kind = kind
        self.tone = tone
        self.title = title
        self.detail = detail
        self.action = action
        self.dismissTitle = dismissTitle
    }
}

/// Hands a composer-area notice (`NoticeKind.inputNotice`) to the chat page's
/// InputNotice slot. `SessionChatView` puts one in the environment of its
/// composer dock while the slot is mounted; elsewhere it is nil and the
/// router keeps the alert.
struct InputNoticePoster {
    let post: (_ title: String, _ detail: String?) -> Void
}

extension EnvironmentValues {
    @Entry var inputNoticePoster: InputNoticePoster?
}

extension View {
    /// Routes one notice slot. Setting the binding posts the notice; the
    /// router clears it when the notice is dismissed, then runs `onDismiss`.
    func noticeRouter(_ notice: Binding<RoutedNotice?>, onDismiss: (() -> Void)? = nil) -> some View {
        modifier(NoticeRouterModifier(notice: notice, onDismiss: onDismiss))
    }

    /// The common call site: the failure is kept as an optional message and
    /// the title is fixed. A non-nil message posts the notice.
    func noticeRouter(_ kind: NoticeKind, title: String, message: Binding<String?>,
                      tone: NoticeTone = .failure, dismissTitle: String = String(localized: "好"),
                      action: NoticeAction? = nil, onDismiss: (() -> Void)? = nil) -> some View {
        noticeRouter(Binding(
            get: {
                message.wrappedValue.map {
                    RoutedNotice(kind, tone: tone, title: title, detail: $0,
                                 action: action, dismissTitle: dismissTitle)
                }
            },
            set: { if $0 == nil { message.wrappedValue = nil } }
        ), onDismiss: onDismiss)
    }

    /// A call site that keeps a flag and a fixed message.
    func noticeRouter(_ kind: NoticeKind, title: String, isPresented: Binding<Bool>, detail: String?,
                      tone: NoticeTone = .failure, dismissTitle: String = String(localized: "好"),
                      onDismiss: (() -> Void)? = nil) -> some View {
        noticeRouter(Binding(
            get: {
                isPresented.wrappedValue
                    ? RoutedNotice(kind, tone: tone, title: title, detail: detail, dismissTitle: dismissTitle)
                    : nil
            },
            set: { if $0 == nil { isPresented.wrappedValue = false } }
        ), onDismiss: onDismiss)
    }
}

/// Where a routed notice lands on this build.
private enum NoticeRoute: Equatable {
    case alert
    case bottomToast
    case inputNotice
    case silent
}

private struct NoticeRouterModifier: ViewModifier {
    @Binding var notice: RoutedNotice?
    let onDismiss: (() -> Void)?
    /// The last notice shown, so the alert keeps its words while it animates out.
    @State private var latched: RoutedNotice?
    /// This router's own toast slot, so its toast is drawn over its own screen
    /// and never under a sheet or in another tab.
    @State private var toastHost = "notice-router-" + UUID().uuidString
    /// A notice whose toast could not be posted (no visible slot): it falls
    /// back to the old alert.
    @State private var alertFallbackKey: String?
    @Environment(\.inputNoticePoster) private var inputNoticePoster

    private func route(for notice: RoutedNotice) -> NoticeRoute {
        if alertFallbackKey != nil, alertFallbackKey == key(for: notice) { return .alert }
        switch notice.kind {
        case .toast:
            // A toast is information only; a notice that offers an action
            // (Open Settings) keeps its alert.
            guard notice.action == nil, BottomToastSettings.isEnabled else { return .alert }
            return .bottomToast
        case .inputNotice:
            guard inputNoticePoster != nil, InputNoticeSlotSettings.enabled else { return .alert }
            return .inputNotice
        // TEMPORARY (notice redesign v1, alert migration): `.danger` and
        // `.emptyState` still present the system alert their call site used
        // to, and `.silent` only logs. Their surfaces (ChatDangerNoticeCard,
        // FullScreenEmptyState) need per-screen placement and are wired call
        // site by call site in a later pass.
        case .danger, .emptyState:
            return .alert
        case .silent:
            return .silent
        }
    }

    /// The notice the system alert presents, or nil.
    private var shown: RoutedNotice? {
        guard let notice, route(for: notice) == .alert else { return nil }
        return notice
    }

    private func key(for notice: RoutedNotice) -> String {
        "\(notice.title)\u{1}\(notice.detail ?? "")"
    }

    /// What identifies the words on screen, so a replaced notice re-latches.
    private var shownKey: String? {
        notice.map(key(for:))
    }

    func body(content: Content) -> some View {
        let onScreen = shown ?? latched
        content
            .alert(onScreen?.title ?? "", isPresented: Binding(
                get: { shown != nil },
                set: { if !$0 { dismiss() } }
            ), presenting: onScreen) { current in
                if let action = current.action {
                    Button(action.title, role: action.role, action: action.run)
                }
                Button(current.dismissTitle, role: .cancel) {}
            } message: { current in
                if let detail = current.detail { Text(detail) }
            }
            // Only the alert path buzzes here: the toast and the InputNotice
            // play their own cue, so a routed notice never vibrates twice.
            .popupHaptic(shown != nil, onScreen?.tone == .success ? .success : .warning)
            .overlay(alignment: .bottom) { RoutedToastSlot(host: toastHost) }
            .onChange(of: shownKey, initial: true) { _, key in
                guard key != nil, let notice else {
                    alertFallbackKey = nil
                    return
                }
                switch route(for: notice) {
                case .silent:
                    ClientDiagnosticsLog.shared.record(kind: "notice.silent", detail: ["title": notice.title])
                    dismiss()
                case .bottomToast:
                    let posted = BottomToastCenter.shared.post(
                        .notice(title: notice.title, detail: notice.detail, isFailure: notice.tone == .failure),
                        host: toastHost)
                    if posted {
                        // Shown: the notice is consumed as if its OK was tapped.
                        dismiss()
                    } else {
                        latched = notice
                        alertFallbackKey = key
                    }
                case .inputNotice:
                    inputNoticePoster?.post(notice.title, notice.detail)
                    dismiss()
                case .alert:
                    latched = notice
                }
            }
    }

    private func dismiss() {
        alertFallbackKey = nil
        guard notice != nil else { return }
        notice = nil
        onDismiss?()
    }
}

/// The router's own bottom toast slot, over the bottom of its content. It
/// reports when that spot is scrolled out of its scroll view, so a toast
/// that would be unseen falls back to the alert instead.
private struct RoutedToastSlot: View {
    let host: String

    var body: some View {
        BottomToastSlot(host: host)
            .onGeometryChange(for: Bool.self) { proxy in
                guard let visible = proxy.bounds(of: .scrollView) else { return true }
                return CGRect(origin: .zero, size: proxy.size).intersects(visible)
            } action: { visible in
                BottomToastCenter.shared.setHostVisible(host, visible)
            }
    }
}
