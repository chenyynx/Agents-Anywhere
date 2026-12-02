import Foundation

/// Transient session feedback belongs to the header, outside message geometry.
enum ChatHeaderStatus: Equatable {
    case networkOffline, deviceOffline, syncing, working, waitingForResponse, stopping
    case information(String)

    var title: String {
        switch self {
        case .networkOffline: String(localized: "网络已断开")
        case .deviceOffline: String(localized: "设备离线")
        // The not-ready state renders as the header glow sweep. It must never
        // carry copy: the "正在同步会话状态…" process text is retired.
        case .syncing: ""
        case .working: String(localized: "正在处理任务")
        case .waitingForResponse: String(localized: "等待回应")
        case .stopping: String(localized: "正在停止…")
        case .information(let message): message
        }
    }
    var detail: String {
        switch self {
        case .networkOffline: String(localized: "网络已断开，草稿和已加载的消息已保留")
        case .deviceOffline: String(localized: "设备离线，等待重新连接")
        default: title
        }
    }
    var symbol: String {
        switch self {
        case .networkOffline: "wifi.slash"
        case .deviceOffline: "desktopcomputer"
        case .waitingForResponse: "hand.raised"
        default: "info.circle"
        }
    }
    /// The not-ready state is visual only: the title and subtitle are swept
    /// by the shared activity shimmer (StatusShimmer). Never a spinner (that
    /// stays reserved for working/stopping) and never copy (see `title`).
    var isGlow: Bool { self == .syncing }
    var isProgress: Bool { self == .working || self == .stopping }
}

/// b1926: opening a session the client already holds must draw its real
/// header from the first frame — the context ring and the plain title — not
/// the new-session folder and the not-ready glow sweep that used to show for
/// 0.3–0.8 s until the live link and the first context reading landed.
/// Kill switch: `defaults write <bundle> ChatHeaderImmediateSessionState.enabled -bool NO`.
nonisolated enum ChatHeaderImmediateSessionState {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "ChatHeaderImmediateSessionState.enabled") as? Bool ?? true
    }

    /// How long a reopened known session keeps the settled header while the
    /// live link reconnects. Device logs (b1923/b1924) put the reconnect at
    /// 0.9–1.1 s after the open; a link still not fresh after this shows the
    /// not-ready glow as before.
    static let openingGrace: TimeInterval = 1.5

    static func holdsSettledHeaderAtOpen(enabled: Bool,
                                         opensFromCachedSnapshot: Bool,
                                         isLocalCreation: Bool,
                                         hasLastKnownRuntimeState: Bool) -> Bool {
        enabled && opensFromCachedSnapshot && !isLocalCreation && hasLastKnownRuntimeState
    }
}

/// The last context reading each session's header showed, so a new page
/// model for the same session can draw the ring on its first frame. Bounded;
/// the newest reading of the session replaces it as soon as one lands.
@MainActor
final class ChatHeaderContextMemo {
    static let shared = ChatHeaderContextMemo()

    private let capacity: Int
    private var bySession: [String: V2ContextUsage] = [:]
    private var order: [String] = []

    init(capacity: Int = 32) {
        self.capacity = max(1, capacity)
    }

    func remember(_ usage: V2ContextUsage, for sessionID: String) {
        if bySession[sessionID] == usage { return }
        bySession[sessionID] = usage
        order.removeAll { $0 == sessionID }
        order.append(sessionID)
        while order.count > capacity {
            bySession.removeValue(forKey: order.removeFirst())
        }
    }

    func lastKnown(for sessionID: String) -> V2ContextUsage? {
        bySession[sessionID]
    }
}

extension SessionChatModel {
    var headerStatus: ChatHeaderStatus? {
        if session.isLocalCreation { return nil }
        if session.network.availability == .offline || session.connection == .offline { return .networkOffline }
        if session.metadata?.connectorStatus == .offline { return .deviceOffline }
        if !session.runtime.isFresh || session.connection == .reconnecting {
            // A decoding/action error is already a toast. It does not establish
            // an offline connection, nor justify showing stale runtime activity.
            // b1926: a known session reopening from cache keeps its plain
            // header through the reconnect grace (`holdsSettledHeader`).
            if holdsSettledHeader { return nil }
            return session.failure == nil ? .syncing : nil
        }
        if session.notices.notices.contains(where: { $0.blocks(session.id) })
            || session.runtime.state?.status == .waitingApproval { return .waitingForResponse }
        if session.runtime.state?.status == .stopping { return .stopping }
        if let reason = session.runtime.state?.statusReason, !reason.isEmpty { return .information(reason) }
        return nil
    }
}
