import SwiftUI

// MARK: - Notice router
//
// Rule ⑨ of the notice redesign: a system alert only confirms an
// irreversible step. Every other error or result goes through this adapter,
// tagged with the zone it will live in. Today each kind except `.silent`
// still presents the same system alert its call site used to, so behaviour
// is unchanged; integration swaps `NoticeRouterModifier.body` (bottom toast,
// InputNotice, danger card, empty state) without touching call sites.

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

private struct NoticeRouterModifier: ViewModifier {
    @Binding var notice: RoutedNotice?
    let onDismiss: (() -> Void)?
    /// The last notice shown, so the alert keeps its words while it animates out.
    @State private var latched: RoutedNotice?

    private var shown: RoutedNotice? {
        guard let notice, notice.kind != .silent else { return nil }
        return notice
    }

    /// What identifies the words on screen, so a replaced notice re-latches.
    private var shownKey: String? {
        notice.map { "\($0.title)\u{1}\($0.detail ?? "")" }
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
            .popupHaptic(shown != nil, onScreen?.tone == .success ? .success : .warning)
            .onChange(of: shownKey, initial: true) { _, key in
                guard key != nil, let notice else { return }
                guard notice.kind != .silent else {
                    ClientDiagnosticsLog.shared.record(kind: "notice.silent", detail: ["title": notice.title])
                    dismiss()
                    return
                }
                latched = notice
            }
    }

    private func dismiss() {
        guard notice != nil else { return }
        notice = nil
        onDismiss?()
    }
}
