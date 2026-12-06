import Foundation

/// The last connector name this install resolved, per connector id.
///
/// Cold launch restores the chat tab from the navigation snapshot before
/// `DashboardLibrary` has emitted its local rows, so the header's device
/// segment finds no connector name and used to fall back to the raw
/// `connectorId` (`Claude · conn_s2HhYD2EJC0…`, b2052 device 2026-12-06) until
/// the library landed a few hundred ms later. The name is tiny and stable, so
/// keep the last one on disk: the first frame draws what the reader saw last
/// time, and a rename or a new device still arrives through the live
/// connector list.
nonisolated enum ConnectorNameMemo {
    private static let key = "aa.connector.nameMemo"

    static func name(for connectorID: V2ConnectorID) -> String? {
        guard let stored = UserDefaults.standard.dictionary(forKey: key) as? [String: String]
        else { return nil }
        return stored[connectorID]
    }

    /// Sign-out must not leave another account's device names behind.
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// Records every named connector. No write when nothing changed: this runs
    /// on every dashboard publish.
    static func remember(_ connectors: [V2Connector]) {
        var stored = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        var changed = false
        for connector in connectors where !connector.name.isEmpty {
            if stored[connector.id] != connector.name {
                stored[connector.id] = connector.name
                changed = true
            }
        }
        if changed { UserDefaults.standard.set(stored, forKey: key) }
    }
}
