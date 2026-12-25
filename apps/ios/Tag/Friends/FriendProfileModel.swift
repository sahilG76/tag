import APIClient
import Foundation
import Observation

/// A friend's profile: their friends-visible boards, read-only, and unfriending them.
@MainActor
@Observable
final class FriendProfileModel {
    /// Where the profile is in loading.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
        /// The viewer can't see this profile. Never says why.
        case notAvailable
    }

    private(set) var phase: Phase = .loading
    /// Who the profile is of, as last read. Only the id is left once the profile isn't available.
    private(set) var friend: Friend
    private(set) var boards: [BoardSummary] = []
    private(set) var isUnfriending = false
    /// The latest failed unfriend's toast.
    private(set) var toast: TagStore.Toast?

    @ObservationIgnored private let backend: any FriendsBackend
    @ObservationIgnored private var loads = 0

    /// - Parameters:
    ///   - friend: The friend as the last screen showed them, for the header while the profile loads.
    ///   - backend: The friends API.
    init(friend: Friend, backend: any FriendsBackend) {
        self.friend = friend
        self.backend = backend
    }

    /// The line under the name: `@maya · she/her · 3 boards`. The count is the boards on screen, once they loaded.
    var subtitle: String {
        let count = boards.count == 1 ? "1 board" : "\(boards.count) boards"
        return ["@\(friend.username)", friend.pronouns, phase == .loaded ? count : nil]
            .compactMap(\.self)
            .joined(separator: " · ")
    }

    /// Reads the profile. A failed refresh keeps what had loaded, or that the profile isn't available; only the latest of overlapping loads counts.
    func load() async {
        if phase == .failed { phase = .loading }
        loads += 1
        let current = loads
        do {
            let profile = try await fetch()
            guard current == loads else { return }
            friend = profile.friend
            boards = profile.boards
            phase = .loaded
        } catch FriendsError.notAvailable {
            guard current == loads else { return }
            showNotAvailable()
        } catch {
            guard current == loads, !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if phase == .loading { phase = .failed }
        }
    }

    /// Ends the friendship.
    ///
    /// - Returns: Whether it ended; otherwise ``toast`` says it failed.
    func unfriend() async -> Bool {
        guard !isUnfriending else { return false }
        let firstName = friend.firstName
        isUnfriending = true
        defer { isUnfriending = false }
        do {
            try await backend.unfriend(userID: friend.id)
            loads += 1
            showNotAvailable()
            return true
        } catch {
            toast = .failure("Couldn't unfriend \(firstName) — try again")
            return false
        }
    }

    private func showNotAvailable() {
        friend = Friend(id: friend.id, username: "", name: "", photoKey: nil, pronouns: nil)
        boards = []
        phase = .notAvailable
    }

    /// Opens the profile by username, looking the friend up again when that username is no longer theirs, since
    /// usernames change any time (Q13).
    private func fetch() async throws -> FriendProfile {
        if !friend.username.isEmpty {
            do {
                let profile = try await backend.profile(username: friend.username)
                if profile.friend.id == friend.id { return profile }
            } catch FriendsError.notAvailable {}
        }
        guard let renamed = try await backend.friends().first(where: { $0.id == friend.id }) else {
            throw FriendsError.notAvailable
        }
        let profile = try await backend.profile(username: renamed.username)
        guard profile.friend.id == friend.id else { throw FriendsError.notAvailable }
        return profile
    }
}
