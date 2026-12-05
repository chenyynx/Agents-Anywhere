import Foundation

/// The composer's single notice slot (notice redesign v1 §④, batch 2).
///
/// The official client seats at most one `InputNotice` above the input
/// (`SessionInputDisclaimer`, one slot, standard / warning / danger); AA used
/// to float every source as a 136–220 pt paged toast under the header. This
/// file is the pure half: it turns every current notice source into
/// `InputNotice` candidates and picks the one the slot shows. The view is
/// `InputNoticeView`; wiring into `SessionChatView` is the integration pass.
///
/// What reaches the slot:
/// - the `ChatToastStore` failure sources `session`, `operation` (send
///   refused included), `command`, `opening`, the settings subpages'
///   sources, and the `notif:<id>` notification notices;
/// - the device-offline and unsaved-work facts, which have no toast today
///   and are passed in directly.
/// - `runtime` (「任务已中断」 with the runtime's reason): the in-timeline
///   neutral card (`ChatInterruptedNoticeCard`) carries no reason text and
///   only exists when a turn was interrupted, so the slot keeps the reason
///   (as `general`) rather than let it vanish;
/// - a command's success while the bottom toast is off (`command-success`,
///   an info toast drawn in the standard skin).
/// What does not:
/// - `sync-recovery` (the self-heal acknowledgement) — silenced (§⑧) while
///   `silencesSelfHeal` is on.

/// The slot's priority order, highest first. The first eight are the
/// redesign's order (会话或连接失败 > 电脑离线 > 需要登录 > 发送被拒 > 命令失败 >
/// 限流/额度 > 需要升级 > 未保存工作); `general` covers any other failure
/// (the store's 「操作未完成」 fallback, the settings subpages) and
/// `notification` the server's notification-type notices, both below them.
enum InputNoticeKind: Int, CaseIterable, Sendable {
    case sessionFailure = 0
    case networkOffline
    case deviceOffline
    case needsSignIn
    case sendRejected
    case commandFailed
    case rateLimited
    case needsUpgrade
    case unsavedWork
    case general
    case notification

    /// The skin a kind is drawn in unless its source says otherwise (a
    /// notification carries its own severity).
    var defaultTier: InputNoticeTier {
        switch self {
        case .sessionFailure, .sendRejected, .commandFailed: .danger
        case .networkOffline, .deviceOffline, .needsSignIn, .rateLimited, .unsavedWork, .general: .warning
        case .needsUpgrade, .notification: .standard
        }
    }

    /// Lower ranks win the slot.
    var rank: Int { rawValue }
}

/// standard: `composerControlFill` card. warning: colored icon only, no fill.
/// danger: text and icon in `failureGlyphFailedColor`.
enum InputNoticeTier: Sendable, Equatable {
    case standard
    case warning
    case danger
}

/// The one trailing / full-width action a notice may carry. Only retry
/// exists today: it is the explicit re-read the old toast's 「刷新状态」 ran,
/// never a replay of the failed action.
enum InputNoticeAction: Sendable, Equatable {
    case retry

    var title: String {
        switch self {
        case .retry: String(localized: "重试")
        }
    }
}

struct InputNotice: Identifiable, Equatable, Sendable {
    /// The source key: a `ChatToastStore` source (`session`, `notif:<id>`, …)
    /// or one of `InputNoticeSources`' fact ids.
    let id: String
    let kind: InputNoticeKind
    let tier: InputNoticeTier
    let title: String
    let detail: String
    let action: InputNoticeAction?
    let isDismissible: Bool

    /// The collapsed line opens into title + detail only when there is detail.
    var isExpandable: Bool { !detail.isEmpty }

    /// What a dismissal is pinned to: the same source with the same copy
    /// stays dismissed, a changed payload is a new notice.
    struct DismissalKey: Hashable, Sendable {
        let id: String
        let title: String
        let detail: String
    }

    var dismissalKey: DismissalKey { DismissalKey(id: id, title: title, detail: detail) }
}

/// Maps the current sources onto slot candidates.
enum InputNoticeSources {
    static let deviceOfflineID = "device-offline"
    static let networkOfflineID = "network-offline"
    static let unsavedWorkID = "unsaved-work"
    /// Sources with a surface of their own; never the slot. Empty since the
    /// integration pass: `runtime` stays in the slot because the timeline's
    /// interrupted card cannot show its reason.
    static let timelineOnlySources: Set<String> = []
    /// The self-heal acknowledgement, silenced by §⑧.
    static let selfHealSources: Set<String> = ["sync-recovery"]

    /// The success sources that fall back to the slot while the bottom toast
    /// is off; shared with their producers, so a rename cannot silently bring
    /// the warning cue back.
    static let commandSuccessSource = "command-success"
    static let switchSuccessSource = "switch-success"

    /// Success reports are information, not input errors: the old success
    /// toast never buzzed, so the slot must not play the warning cue for them.
    static func isSilentSuccess(_ id: String) -> Bool {
        id == commandSuccessSource || id == switchSuccessSource
    }

    /// Server codes that read as a usage limit. No producer sends one yet
    /// (429 is classified `.transient` without a code); provisional until
    /// the contract names them.
    static let rateLimitCodes: Set<String> = ["rate_limited", "rate_limit_exceeded", "quota_exceeded", "usage_limit_reached"]
    /// Server codes that read as "this client is too old". Same caveat.
    static let upgradeCodes: Set<String> = ["upgrade_required", "client_outdated", "unsupported_client_version"]

    /// The kind a store entry maps to, from its source and the failure the
    /// store holds for it.
    static func kind(source: String, failure: V2ClientFailure?) -> InputNoticeKind {
        if source.hasPrefix("notif:") { return .notification }
        if let code = failure?.code {
            if rateLimitCodes.contains(code) { return .rateLimited }
            if upgradeCodes.contains(code) { return .needsUpgrade }
        }
        if failure?.kind == .authentication { return .needsSignIn }
        switch source {
        case "session", "opening": return .sessionFailure
        case "operation": return .sendRejected
        case "command": return .commandFailed
        default: return .general
        }
    }

    static func tier(for severity: ChatToastSeverity) -> InputNoticeTier {
        switch severity {
        case .error: .danger
        case .warning: .warning
        case .info: .standard
        }
    }

    /// One store entry as a slot candidate, or nil when the source never
    /// reaches the slot.
    static func notice(for toast: ChatToast, failure: V2ClientFailure?, silencesSelfHeal: Bool = true) -> InputNotice? {
        let source = toast.id
        if timelineOnlySources.contains(source) { return nil }
        if silencesSelfHeal, selfHealSources.contains(source) { return nil }
        let resolvedKind = Self.kind(source: source, failure: failure)
        // A notification carries its own severity; so does an info toast (a
        // success that fell back from the bottom toast), which must not read
        // as a warning.
        let resolvedTier = resolvedKind == .notification || toast.severity == .info
            ? Self.tier(for: toast.severity) : resolvedKind.defaultTier
        return InputNotice(id: source, kind: resolvedKind, tier: resolvedTier, title: toast.title, detail: toast.message,
                           action: toast.canRetry ? .retry : nil, isDismissible: true)
    }

    /// The connected computer is offline. The composer cannot send until it
    /// returns; the slot says so instead of a header banner.
    /// The phone's own network is down; the header drops the copy and the
    /// composer shows this capsule instead (pp 2026-12-05).
    static var networkOffline: InputNotice {
        // The official offline pair (`check_your_internet_and_try_again`),
        // the same copy the full-screen offline state uses.
        InputNotice(id: networkOfflineID, kind: .networkOffline, tier: InputNoticeKind.networkOffline.defaultTier,
                    title: String(localized: "您已离线"),
                    detail: String(localized: "请检查您的网络连接。"),
                    action: nil, isDismissible: true)
    }

    static func deviceOffline(deviceName: String?) -> InputNotice {
        let detail: String
        if let deviceName, !deviceName.isEmpty {
            detail = String(localized: "\(deviceName) 重新上线后即可继续发送。")
        } else {
            detail = String(localized: "电脑重新上线后即可继续发送。")
        }
        return InputNotice(id: deviceOfflineID, kind: .deviceOffline, tier: InputNoticeKind.deviceOffline.defaultTier,
                           title: String(localized: "电脑已离线"), detail: detail, action: nil, isDismissible: true)
    }

    /// Unsaved work (a draft that could not be stored, an edit not yet
    /// written). No producer exists today; the caller supplies the copy.
    static func unsavedWork(title: String, detail: String) -> InputNotice {
        InputNotice(id: unsavedWorkID, kind: .unsavedWork, tier: InputNoticeKind.unsavedWork.defaultTier,
                    title: title, detail: detail, action: nil, isDismissible: true)
    }

    /// Every candidate, in store order followed by the direct facts. The
    /// slot breaks ties by this order.
    static func candidates(store: ChatToastStore, extra: [InputNotice] = [],
                           silencesSelfHeal: Bool = true) -> [InputNotice] {
        let fromStore = store.items.compactMap {
            Self.notice(for: $0, failure: store.failure(for: $0.id), silencesSelfHeal: silencesSelfHeal)
        }
        return fromStore + extra
    }
}

/// The slot's dismissal state. The slot shows the highest-priority candidate
/// the user has not closed; closing one reveals the next. A dismissal is
/// pinned to the notice's copy (`DismissalKey`) and dropped once that notice
/// leaves the candidates, so the same copy landing again later is a fresh
/// observation — the same rule `ChatToastStore` keeps for its sources.
struct InputNoticeSlot: Equatable, Sendable {
    private(set) var dismissed: Set<InputNotice.DismissalKey> = []

    /// The notice the slot shows, or nil.
    func current(from candidates: [InputNotice]) -> InputNotice? {
        var best: InputNotice?
        for candidate in candidates where !dismissed.contains(candidate.dismissalKey) {
            // Strictly lower rank only: the earlier candidate wins a tie.
            if let current = best, current.kind.rank <= candidate.kind.rank { continue }
            best = candidate
        }
        return best
    }

    /// How many other undismissed candidates wait behind the shown one.
    func waitingCount(in candidates: [InputNotice]) -> Int {
        max(0, candidates.filter { !dismissed.contains($0.dismissalKey) }.count - 1)
    }

    mutating func dismiss(_ notice: InputNotice) {
        guard notice.isDismissible else { return }
        dismissed.insert(notice.dismissalKey)
    }

    /// Forget dismissals whose notice is gone.
    mutating func prune(keeping candidates: [InputNotice]) {
        let present = Set(candidates.map(\.dismissalKey))
        dismissed = dismissed.intersection(present)
    }
}

/// Kill switch for the composer notice slot (`ChatToastNoticeSlot`).
/// `defaults write <bundle-id> InputNoticeSlot.enabled -bool NO` restores the
/// old paged `ChatErrorToasts` wherever the slot replaced it.
nonisolated enum InputNoticeSlotSettings {
    static let defaultsKey = "InputNoticeSlot.enabled"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }
}
