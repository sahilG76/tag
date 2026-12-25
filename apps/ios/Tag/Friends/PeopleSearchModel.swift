import Foundation
import Observation

/// Username search as the viewer types. Only the latest text's answer shows.
@MainActor
@Observable
final class PeopleSearchModel {
    /// What shows under the field.
    enum Phase: Equatable {
        /// Nothing typed.
        case start
        case searching
        case loaded
        case failed
        case rateLimited
    }

    /// The text in the field.
    var text = ""
    private(set) var phase: Phase = .start
    /// The username ``people`` were found for, without `@`.
    private(set) var searched = ""

    private var results: [Person] = []
    private var resultsMoment = 0

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let backend: any FriendRequestsBackend
    @ObservationIgnored private let requests: FriendRequestsModel
    @ObservationIgnored private let pause: Duration

    /// - Parameters:
    ///   - backend: The username search API.
    ///   - requests: The viewer's requests, which decide each person's button.
    ///   - pause: How long typing rests before a search.
    init(backend: any FriendRequestsBackend, requests: FriendRequestsModel, pause: Duration = .milliseconds(300)) {
        self.backend = backend
        self.requests = requests
        self.pause = pause
    }

    /// The people found, each as they stand now, without anyone who turned out not to exist.
    var people: [Person] {
        results.filter { !requests.isMissing($0, asOf: resultsMoment) }.map { requests.current($0, asOf: resultsMoment) }
    }

    /// Searches for the text once typing rests. A newer call replaces it.
    func textChanged() async {
        generation += 1
        let mine = generation
        guard !query.isEmpty else {
            results = []
            searched = ""
            phase = .start
            return
        }
        if phase != .loaded || results.isEmpty { phase = .searching }
        try? await Task.sleep(for: pause)
        guard mine == generation, !Task.isCancelled else { return }
        await search()
    }

    /// Searches for the text now: Retry, the keyboard's Search, or after a request turned out to be gone.
    func search() async {
        generation += 1
        let mine = generation
        let query = query
        guard !query.isEmpty else { return }
        if phase != .loaded || results.isEmpty { phase = .searching }
        let started = requests.moment
        do {
            let found = try await backend.searchPeople(query)
            guard mine == generation else { return }
            requests.learn(from: found, asOf: started)
            results = found
            resultsMoment = started
            searched = query
            phase = .loaded
        } catch {
            guard mine == generation else { return }
            results = []
            phase = error as? FriendRequestFailure == .rateLimited ? .rateLimited : .failed
        }
    }

    private var query: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed).prefix(64))
    }
}
