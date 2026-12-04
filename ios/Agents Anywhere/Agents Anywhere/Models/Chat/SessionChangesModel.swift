import Foundation
import Observation

/// The Changes sheet's load state. The loaders are injected so the view can
/// be tested without a repository and so a retry re-runs the same read.
///
/// Scope (M4a, official `DiffScopeStore`): the sheet opens on the server's
/// default branch diff; the scope menu's data is read once per sheet
/// lifetime, and picking an option or a commit re-reads only the diff.
@MainActor @Observable
final class SessionChangesModel {
    enum Phase {
        case loading
        case loaded(V2SessionChanges)
        case failed(String)
    }

    /// What the reader picked. `nil` is the server's default branch view,
    /// which is the `all` option (`pushedCommitsAndOwnEdits`).
    enum Selection: Hashable {
        case option(V2SessionChangeScopes.Option)
        case commit(V2SessionChangeScopes.Commit)
    }

    private(set) var phase: Phase = .loading
    /// Bumped after every successful read. The sheet keys each file section
    /// on it, so a retry that returns a different patch rebuilds the parsed
    /// lines instead of reusing the previous load's `@State`.
    private(set) var revision = 0
    private(set) var scopes: V2SessionChangeScopes = .unsupported
    private(set) var selection: Selection?
    /// The newest payload that loaded, kept through later loads and
    /// failures so the title does not flash back to "Changes" on every
    /// scope switch.
    private(set) var lastLoaded: V2SessionChanges?
    /// Each read takes a ticket; only the newest ticket may publish, so a
    /// slow read for a scope the reader already left never overwrites the
    /// scope they are looking at.
    @ObservationIgnored private var ticket = 0
    @ObservationIgnored private var scopesLoaded = false
    @ObservationIgnored private let load: @MainActor (V2SessionChangesQuery) async throws -> V2SessionChanges
    @ObservationIgnored private let loadScopes: @MainActor () async -> V2SessionChangeScopes

    init(
        load: @escaping @MainActor (V2SessionChangesQuery) async throws -> V2SessionChanges,
        loadScopes: @escaping @MainActor () async -> V2SessionChangeScopes
    ) {
        self.load = load
        self.loadScopes = loadScopes
    }

    /// A sheet without a scope menu (tests, older call sites).
    convenience init(load: @escaping @MainActor () async throws -> V2SessionChanges) {
        self.init(load: { _ in try await load() }, loadScopes: { .unsupported })
    }

    var query: V2SessionChangesQuery {
        switch selection {
        case nil: .branchDefault
        case let .option(option): .option(option)
        case let .commit(commit): .commit(commit.sha)
        }
    }

    /// The official source annotation for what the page shows, or nil when
    /// the menu is not in play (older server, non-git session).
    var source: String? {
        guard scopes.supported, scopes.isGit else { return nil }
        switch selection {
        case nil: return scopes.option("all")?.source
        case let .option(option): return option.source
        case .commit: return "commit"
        }
    }

    /// Whether the title carries the scope menu. It stays available while a
    /// scope loads or after it fails, so a scope that cannot be read never
    /// traps the reader in it. A non-git session's rebuilt diff (`source`
    /// cumulative/turn) has no git scopes to switch between.
    var showsMenu: Bool {
        guard scopes.offersChoice else { return false }
        guard let lastLoaded else { return true }
        return lastLoaded.isGit && lastLoaded.source == nil
    }

    /// True when "all" is only the uncommitted worktree (on the integration
    /// branch itself), so its note must not promise branch commits.
    var defaultIsWorktreeOnly: Bool {
        scopes.option("all")?.base == "HEAD"
    }

    func isSelected(_ option: V2SessionChangeScopes.Option) -> Bool {
        switch selection {
        case nil: option.id == "all"
        case let .option(current): current.id == option.id
        case .commit: false
        }
    }

    /// First open: the diff and the menu data in parallel; the menu never
    /// delays or fails the diff.
    func open() async {
        guard !scopesLoaded else {
            await reload()
            return
        }
        scopesLoaded = true
        await loadWithScopes()
    }

    /// The failure page's retry: the diff again, and the menu again when the
    /// first read left it empty (a transient failure reads as unsupported).
    func retry() async {
        if scopes.offersChoice {
            await reload()
        } else {
            await loadWithScopes()
        }
    }

    private func loadWithScopes() async {
        let loadScopes = loadScopes
        let menu = Task { await loadScopes() }
        let value = await withTaskCancellationHandler {
            await reload()
            return await menu.value
        } onCancel: {
            menu.cancel()
        }
        guard !Task.isCancelled else { return }
        scopes = value
    }

    func select(_ selection: Selection?) async {
        var normalized = selection
        if case let .option(option)? = selection, option.id == "all" {
            normalized = nil
        }
        guard normalized != self.selection else { return }
        self.selection = normalized
        await reload()
    }

    func reload() async {
        ticket += 1
        let mine = ticket
        let query = query
        phase = .loading
        do {
            let value = try await load(query)
            guard !Task.isCancelled, mine == ticket else { return }
            revision += 1
            lastLoaded = value
            phase = .loaded(value)
        } catch is CancellationError {
            // The sheet closed; its stale state is no longer visible.
        } catch {
            guard !Task.isCancelled, mine == ticket else { return }
            phase = .failed(error.localizedDescription)
        }
    }
}
