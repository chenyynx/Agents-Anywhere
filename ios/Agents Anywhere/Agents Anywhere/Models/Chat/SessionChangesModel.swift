import Foundation
import Observation

/// The Changes sheet's load state. The loaders are injected so the view can
/// be tested without a repository and so a retry re-runs the same read.
///
/// Scope (M4a, official `DiffScopeStore`): the sheet opens on the server's
/// default branch diff; the scope menu's data is read once per sheet
/// lifetime, and picking an option or a commit re-reads only the diff.
///
/// Turn scope (M4b part 2): "本轮编辑" reads one turn's own edits
/// (`scope=turn`). The server lists the turns itself, so the item can appear
/// even when the connector has no git scopes (an older connector, a non-git
/// session); the menu then offers "全部变更" plus the turns.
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
        case turn(V2SessionChangeScopes.Turn)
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
    /// The turn the end-of-turn band that opened this sheet summarized; nil
    /// when the sheet was opened some other way.
    let currentTurnId: V2TurnID?

    init(
        load: @escaping @MainActor (V2SessionChangesQuery) async throws -> V2SessionChanges,
        loadScopes: @escaping @MainActor () async -> V2SessionChangeScopes,
        currentTurnId: V2TurnID? = nil
    ) {
        self.load = load
        self.loadScopes = loadScopes
        self.currentTurnId = currentTurnId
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
        case let .turn(turn): .turn(turn.id)
        }
    }

    /// The official source annotation for what the page shows, or nil when
    /// the menu is not in play (older server, non-git session).
    var source: String? {
        if case .turn? = selection { return "turn" }
        guard scopes.supported, scopes.isGit else { return nil }
        switch selection {
        case nil: return scopes.option("all")?.source
        case let .option(option): return option.source
        case .commit: return "commit"
        case .turn: return "turn"
        }
    }

    /// Whether the title carries the scope menu. It stays available while a
    /// scope loads or after it fails, so a scope that cannot be read never
    /// traps the reader in it. A non-git session's rebuilt diff (`source`
    /// cumulative/turn) has no git scopes to switch between.
    ///
    /// The turn items are the exception: they read the session's own edits,
    /// not git, so they stay on offer over a rebuilt diff too. A turn page
    /// itself carries no payload-level `source`.
    var showsMenu: Bool {
        guard scopes.offersChoice else { return false }
        guard let lastLoaded else { return true }
        if scopes.offersTurns { return lastLoaded.isGit }
        return lastLoaded.isGit && lastLoaded.source == nil
    }

    /// The git options the menu lists. Without git scopes (older connector,
    /// non-git session) only the default view is offered next to the turns.
    var menuOptions: [V2SessionChangeScopes.Option] {
        let git = scopes.supported && scopes.isGit ? scopes.options : []
        if git.contains(where: { $0.id == "all" }) { return git }
        let all = V2SessionChangeScopes.Option(
            id: "all", source: "pushedCommitsAndOwnEdits", base: nil, head: nil
        )
        return [all] + git
    }

    /// "本轮编辑": the turn the band that opened this sheet summarized.
    ///
    /// The band's own id wins over the server's ordering: the two read
    /// different windows (the band's has no sub-agent child rows), so the
    /// server's newest turn can be another one. A band turn the server did
    /// not list is still read by id (`scope=turn&turn=<id>`) rather than
    /// swapped for `turns[0]`: the server answers 404 when it really is gone
    /// and the page says so, instead of showing another turn under this
    /// name. Without a band id the server's newest turn is used.
    var latestTurn: V2SessionChangeScopes.Turn? {
        guard scopes.offersTurns else { return nil }
        guard let currentTurnId, !currentTurnId.isEmpty else { return scopes.turns.first }
        return scopes.turns.first { $0.id == currentTurnId }
            ?? V2SessionChangeScopes.Turn(
                id: currentTurnId, fileCount: 0, startedAt: nil, endedAt: nil, partial: nil
            )
    }

    /// The other turns, newest first, for the "更早的回合" submenu.
    var olderTurns: [V2SessionChangeScopes.Turn] {
        guard let latest = latestTurn else { return [] }
        return scopes.turns.filter { $0.id != latest.id }
    }

    func isSelected(_ turn: V2SessionChangeScopes.Turn) -> Bool {
        if case let .turn(current)? = selection { return current.id == turn.id }
        return false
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
        case .commit, .turn: false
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
