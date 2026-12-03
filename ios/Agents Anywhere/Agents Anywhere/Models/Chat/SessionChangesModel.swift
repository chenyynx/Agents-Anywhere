import Foundation
import Observation

/// The Changes sheet's load state. The loader is injected so the view can be
/// tested without a repository and so a retry re-runs the same read.
@MainActor @Observable
final class SessionChangesModel {
    enum Phase {
        case loading
        case loaded(V2SessionChanges)
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    /// Bumped after every successful read. The sheet keys each file section
    /// on it, so a retry that returns a different patch rebuilds the parsed
    /// lines instead of reusing the previous load's `@State`.
    private(set) var revision = 0
    @ObservationIgnored private let load: @MainActor () async throws -> V2SessionChanges

    init(load: @escaping @MainActor () async throws -> V2SessionChanges) {
        self.load = load
    }

    func reload() async {
        phase = .loading
        do {
            let value = try await load()
            guard !Task.isCancelled else { return }
            revision += 1
            phase = .loaded(value)
        } catch is CancellationError {
            // The sheet closed; its stale state is no longer visible.
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(error.localizedDescription)
        }
    }
}
