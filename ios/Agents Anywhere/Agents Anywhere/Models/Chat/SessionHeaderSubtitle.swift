import Foundation

/// The line under the session title: "Agent · 设备". One source shared by the
/// chat header and the SubAgent panel's subtitle (§3.3) so the two always read
/// the same values.
enum SessionHeaderSubtitle {
    static func text(metadata: V2SessionMeta?, deviceName: String?, fallbackRuntimeName: String?) -> String {
        // The exact chain the header used before it moved here: the configured
        // instance name, then the runtime id, then the fallback, then "Agent".
        let configured = metadata?.runtimeName ?? metadata?.runtime
        let runtime = configured ?? fallbackRuntimeName
        let name = runtime ?? String(localized: "Agent")
        // The device segment is a *name* only. It used to fall back to
        // `metadata.connectorId`, which the reader saw as a raw id
        // (`Claude · conn_s2HhYD2EJC0…`) on every cold start until the
        // dashboard library's connector list landed (b2052 device 2026-12-06).
        // An unknown device is better left out than spelled as an id; the
        // caller supplies the last known name from `ConnectorNameMemo` so the
        // first frame usually has it.
        return [name, deviceName].compactMap { $0 }.joined(separator: " · ")
    }
}
