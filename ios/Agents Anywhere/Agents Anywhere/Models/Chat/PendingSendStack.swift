import Foundation

/// Kill switch for the pending-send stack (notice redesign batch 3).
///
/// ON (default): a send while the phone is offline or the session link is
/// down joins the send queue and clears the composer; waiting messages are
/// drawn by the pending stack above the composer (bubble + status capsule +
/// waiting sheet) instead of the timeline tail, and `SendQueueBanner` stands
/// down.
///
/// OFF: the pre-batch-3 behaviour exactly — the send key stays disabled while
/// offline (the draft stays in the composer), queued messages draw as
/// `QueuedMessageRow` in the timeline tail and a paused queue shows
/// `SendQueueBanner`.
///
/// Read live (not cached) so a test or a debug toggle takes effect at once.
/// `defaults write <bundle> PendingSendStack.enabled -bool NO` turns it off.
nonisolated enum PendingSendStack {
    static let defaultsKey = "PendingSendStack.enabled"

    /// Test override; nil means "read the defaults key".
    nonisolated(unsafe) static var override: Bool?

    static var enabled: Bool {
        if let override { return override }
        return UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }
}

/// The status capsule under the pending bubble. A pure value so the copy and
/// its visibility rules are unit-tested without a view.
///
/// Copy (official):
/// - one message, offline: 「您已离线。重新连接后将发送您的消息。」
/// - several: 「N 条等待中 · …」 — the reason follows the dot and the capsule
///   truncates it on one line; tapping opens the waiting sheet.
/// - a failed send keeps the old banner's only action, retry, on the capsule.
/// - a single message waiting for the running turn needs no capsule: the
///   bubble alone says it.
nonisolated struct PendingSendCapsule: Equatable {
    enum Tone: Equatable { case offline, failure, waiting }

    let count: Int
    let tone: Tone
    /// The session's agent (Claude / Codex / DSH…), named in the waiting
    /// status like the composer placeholder. AA is multi-agent; the official
    /// app's fixed 「Claude」 copy must not be hardcoded here.
    let agentName: String

    /// Several waiting messages open the sheet; one is already fully visible.
    var opensSheet: Bool { count > 1 }
    /// Only a failure pause needs the user to act; offline resumes by itself.
    var offersRetry: Bool { tone == .failure }

    var text: String {
        let reason: String
        switch tone {
        case .offline: reason = String(localized: "您已离线。重新连接后将发送您的消息。")
        // Official Chat page status label (`queued_message_not_sent`).
        case .failure: reason = String(localized: "未送达")
        // Official Chat page status label (`queued_message_status_waiting`),
        // with AA's chosen agent swapped in for the official fixed 「Claude」.
        // The sheet's 「%@ 会尽快读取这些消息」 is a separate note.
        case .waiting: reason = String(localized: "正在等待 \(agentName)")
        }
        guard count > 1 else { return reason }
        return String(localized: "\(count) 条等待中") + " · " + reason
    }

    /// - Parameters:
    ///   - count: waiting messages the stack draws.
    ///   - pause: the queue's display pause (`V2SessionModel.queuePauseForDisplay`).
    ///   - isOffline: the send path is down (`V2SessionModel.isSendPathOffline`).
    static func resolve(count: Int, pause: V2SendQueuePause?, isOffline: Bool,
                        agentName: String) -> PendingSendCapsule? {
        guard count > 0 else { return nil }
        let tone: Tone
        switch pause {
        // An explicit failure wins over the offline derivation, exactly as
        // the old banner's copy did: the user can still retry it.
        case .failure?: tone = .failure
        // An explicit offline pause (an upload hit "not connected") is
        // sticky until a retry. Once the path is back it must not keep
        // saying «您已离线» with no way out: it offers the retry the old
        // banner always had. (A derived offline pause implies `isOffline`.)
        case .offline?: tone = isOffline ? .offline : .failure
        case nil: tone = isOffline ? .offline : .waiting
        }
        // One waiting message still gets the official status line: the
        // official Chat stack always draws `QueuedMessagesLine` above the
        // composer (pp 2026-12-05: a single queued message showed no line and
        // looked already sent).
        return PendingSendCapsule(count: count, tone: tone, agentName: agentName)
    }
}
