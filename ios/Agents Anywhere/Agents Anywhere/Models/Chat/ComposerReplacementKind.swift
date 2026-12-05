import Foundation

/// Kill switch for the read-only composer replacement bar (notice redesign
/// v1 §⑤). OFF restores the pre-redesign composer in every case, including the
/// archived stand-in and a session driven elsewhere; the takeover request then
/// has no bar to start from, exactly as the switch promises a full rollback.
/// `defaults write <bundle> ReadOnlyReplacementBar.enabled -bool NO` turns it
/// off; the takeover switch in AddToChatSheet stays reachable either way.
nonisolated enum ReadOnlyReplacementBarSettings {
    static let defaultsKey = "ReadOnlyReplacementBar.enabled"

    /// Test override; nil means "read the defaults key".
    nonisolated(unsafe) static var override: Bool?

    static var isEnabled: Bool {
        if let override { return override }
        return UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }
}

/// Why the composer is replaced by a read-only bar (notice redesign v1 §⑤).
/// Pure so the order is testable: archived beats "controlled elsewhere",
/// which beats a plain read-only session.
enum ComposerReplacementKind: Equatable, Sendable {
    /// The session cannot be written from here for another reason.
    case readOnly
    /// The session is archived; it can only be read.
    case archived
    /// Another client drives the session (`metadata.takeover == false`);
    /// taking it over makes the composer come back.
    case controlledElsewhere

    /// - Parameters:
    ///   - archived: `V2SessionMeta.archived`.
    ///   - takeover: `V2SessionMeta.takeover`; nil while metadata is unknown,
    ///     which never replaces the composer (it would flash on open).
    ///   - readOnly: any other caller-known read-only fact.
    static func resolve(archived: Bool, takeover: Bool?, readOnly: Bool = false) -> ComposerReplacementKind? {
        if archived { return .archived }
        if takeover == false { return .controlledElsewhere }
        if readOnly { return .readOnly }
        return nil
    }

    var title: String {
        switch self {
        case .readOnly: String(localized: "会话为只读")
        case .archived: String(localized: "会话已归档")
        case .controlledElsewhere: String(localized: "会话由其他设备控制")
        }
    }

    var detail: String {
        switch self {
        case .readOnly: String(localized: "此会话不能在这里发送消息。")
        case .archived: String(localized: "已归档的会话只能查看。")
        case .controlledElsewhere: String(localized: "接管后可在这里继续发送消息。")
        }
    }

    /// Only a session driven elsewhere offers 「接管」.
    var offersTakeover: Bool { self == .controlledElsewhere }
}
