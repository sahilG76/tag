import APIClient
import Foundation
import Observation

/// Profile search: the text being typed and the viewer's boards and Tags that match it.
///
/// A search runs shortly after typing pauses, or at once on the keyboard's Search. Each one replaces the last, whose
/// late answers are dropped, and the results on screen stay until the next ones arrive.
@MainActor
@Observable
final class ProfileSearchModel {
    /// What the screen shows.
    enum Phase: Equatable {
        /// Before typing: recently viewed products only.
        case start
        case loading
        case loaded
        case failed
    }

    /// The text in the search bar, exactly as typed. Without a word in it, the screen returns to ``Phase/start``.
    var text = "" {
        didSet {
            if text != oldValue { textChanged() }
        }
    }
    private(set) var phase: Phase = .start
    /// The search the results are for.
    private(set) var query = ""
    private(set) var results = ProfileSearchResults(tags: [], boards: [])

    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    /// - Parameters:
    ///   - backend: The boards API.
    ///   - pause: How long typing must stop before a search runs.
    init(backend: any BoardsBackend, pause: Duration = .milliseconds(250)) {
        self.backend = backend
        self.pause = pause
    }

    /// Runs the text in the search bar now, without waiting for typing to pause. Does nothing when its results show.
    func submit() async {
        guard let wanted, phase != .loaded || query != wanted else { return }
        await run(wanted, after: .zero).value
    }

    /// Runs the current search again, keeping its results on screen, after Tags or boards may have changed.
    ///
    /// A failure keeps the results.
    func refresh() async {
        guard let wanted else { return }
        await run(wanted, after: .zero).value
    }

    private func textChanged() {
        guard let typed = SearchModel.query(from: text) else {
            task?.cancel()
            generation += 1
            wanted = nil
            query = ""
            results = ProfileSearchResults(tags: [], boards: [])
            phase = .start
            return
        }
        if typed != wanted { run(typed, after: pause) }
    }

    @discardableResult
    private func run(_ search: String, after delay: Duration) -> Task<Void, Never> {
        task?.cancel()
        generation += 1
        wanted = search
        if phase != .loaded { phase = .loading }
        let current = generation
        let task = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard current == generation else { return }
            await fetch(search, generation: current)
        }
        self.task = task
        return task
    }

    private func fetch(_ search: String, generation current: Int) async {
        do {
            let found = try await backend.search(search)
            guard current == generation else { return }
            results = found
            query = search
            phase = .loaded
        } catch {
            guard current == generation, phase != .loaded || query != search else { return }
            phase = .failed
        }
    }
}
