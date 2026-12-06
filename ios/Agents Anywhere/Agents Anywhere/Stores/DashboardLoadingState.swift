import Observation

/// The dashboard's loading flags, kept off `AppState`.
///
/// SwiftUI subscribes a view to every property of an `@Observable` object it
/// reads. `isDashboardLoading` flips on every dashboard refresh — that is, on
/// every return to the foreground — and b2046 (2026-12-06 09:12–09:13) still
/// rebuilt `ChatShellView` three times per return with frames stalling
/// 399–1,616 ms, even after the reads had been moved into the child views.
///
/// The official app keeps loading state on the small views that draw a
/// spinner (`ClaudeCoreUI.ChatInputControlWrapper._isLoading`,
/// `ClaudeCoreUI.PaginationFooter.isLoading`,
/// `ClaudeChatListUI.RecentsSectionHeader.isLoading`,
/// `ClaudeCoreUIState.PromptAction.isLoading`) and its tab shell
/// (`ClaudeCoreUI.TabPagesController`, `TabPageState`, `TabPageReader`)
/// carries no loading flag at all.
///
/// `AppState.dashboardLoading` is a `let`, so reading it subscribes the
/// reader to nothing; only a view that reads `isLoading` observes this
/// object, and that is the view that shows the spinner.
@MainActor @Observable
final class DashboardLoadingState {
    var isLoading = false
}
