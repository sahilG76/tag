import APIClient
import Foundation
import Observation

/// Everyone the viewer is friends with.
///
/// The Friends feed's count, the Friends list and Profile's count all read from it, so they can't disagree. A failed refresh keeps what
/// is showing, and someone unfriended leaves at once and never comes back with an older answer.
@MainActor
@Observable
final class FriendsListModel {
    /// Where the list is in loading.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    private(set) var phase: Phase = .loading
    /// By name, as the API orders them.
    private(set) var friends: [Friend] = []
    /// The latest failed refresh's toast.
    private(set) var toast: TagStore.Toast?

    @ObservationIgnored private let backend: any FriendsBackend
    @ObservationIgnored private var loads = 0

    /// - Parameter backend: The friends API.
    init(backend: any FriendsBackend) {
        self.backend = backend
    }

    /// The list's title: `12 friends`, `1 friend`, or `Friends` when there are none or they aren't known yet.
    var title: String {
        switch friends.count {
        case 0: "Friends"
        case 1: "1 friend"
        default: "\(friends.count) friends"
        }
    }

    /// The friends whose name or username contains the text, ignoring case, accents and a leading `@`. Everyone when
    /// there is no text.
    ///
    /// - Parameter text: The text as typed.
    func matching(_ text: String) -> [Friend] {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return friends }
        let username = query.hasPrefix("@") ? String(query.dropFirst()) : query
        return friends.filter { $0.name.localizedStandardContains(query) || $0.username.localizedStandardContains(username) }
    }

    /// Reads the list again. Only the latest of overlapping loads counts.
    ///
    /// - Parameter quietly: Whether to skip the toast when a list already showing can't be refreshed.
    func load(quietly: Bool = false) async {
        if phase == .failed { phase = .loading }
        loads += 1
        let current = loads
        do {
            let answer = try await backend.friends()
            guard current == loads else { return }
            friends = answer
            phase = .loaded
        } catch {
            guard current == loads, !TagAPI.isCancellation(error) else { return }
            if phase != .loaded {
                phase = .failed
            } else if !quietly {
                toast = .failure("Couldn't refresh your friends — try again")
            }
        }
    }

    /// Takes someone out at once, after the viewer unfriended them or their profile stopped being available, then reads
    /// the list again.
    ///
    /// - Parameter friendID: The person.
    func forget(friendID: String) async {
        friends.removeAll { $0.id == friendID }
        await load(quietly: true)
    }
}
