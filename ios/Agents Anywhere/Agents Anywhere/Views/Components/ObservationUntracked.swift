import Observation

/// Evaluates `body` without registering its `@Observable` reads on the view
/// whose body (or initializer) is running. Nested tracking scopes swallow
/// their own accesses, so the enclosing SwiftUI update never sees them.
///
/// For reads that must not become dependencies: a one-shot initial value, or
/// a diagnostic that must not change what it measures (b1892: the shell's
/// body-cause probe hashed `appState.sessions` and friends, which subscribed
/// the shell body — and the tab pages' hosting root — to every session list
/// update).
@MainActor
func observationUntracked<T>(_ body: () -> T) -> T {
    var result: T?
    withObservationTracking {
        result = body()
    } onChange: {}
    return result!
}
