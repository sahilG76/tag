import Foundation
import Observation

/// The viewer's friend requests both ways, and every change to them.
///
/// Friend requests, Add friends and the empty feed all read from it, so they can't disagree. A change shows at once
/// and outranks any list or search that was asked for before it was confirmed.
@MainActor
@Observable
final class FriendRequestsModel {
    /// Where the lists are in loading.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    static let goneMessage = "This request is no longer available"
    static let rateLimitedMessage = "Too many requests for now. Try again later."

    private(set) var phase: Phase = .loading
    /// How many requests were accepted here, so the feed knows to refresh.
    private(set) var acceptedCount = 0
    private(set) var toast: TagStore.Toast?

    private enum Outcome {
        case saved
        case failed
        case gone
        /// Another change for them is still being saved.
        case ignored
    }

    private struct Change {
        let person: Person
        let moment: Int
    }

    private var lists = FriendRequestLists(incoming: [], outgoing: [])
    private var listsMoment = 0
    private var changes: [String: Change] = [:]
    private var busy: Set<String> = []
    /// Counts changes. What was asked for at a lower moment is older than a change.
    private(set) var moment = 0

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private let backend: any FriendRequestsBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent) -> Void

    /// - Parameters:
    ///   - backend: The friend request API.
    ///   - capture: Sends an analytics event, always without properties.
    init(
        backend: any FriendRequestsBackend,
        capture: @escaping @MainActor (AnalyticsEvent) -> Void = { Analytics.capture($0) }
    ) {
        self.backend = backend
        self.capture = capture
    }

    /// Requests waiting on the viewer, newest first.
    var incoming: [Person] {
        lists.incoming.map { current($0, asOf: listsMoment) }.filter {
            if case .incoming = $0.connection { true } else { false }
        }
    }

    /// Requests the viewer sent that show as Requested, newest first.
    var outgoing: [Person] {
        let listed = Set(lists.outgoing.map(\.id))
        let added = changes.values
            .filter { $0.moment > listsMoment && !listed.contains($0.person.id) }
            .sorted { $0.moment > $1.moment }
            .map(\.person)
        return (added + lists.outgoing.map { current($0, asOf: listsMoment) }).filter {
            if case .requested = $0.connection { true } else { false }
        }
    }

    /// Someone as they stand now, given when they were asked for.
    ///
    /// - Parameters:
    ///   - person: The person as the API answered.
    ///   - moment: ``moment`` when the call started.
    func current(_ person: Person, asOf moment: Int) -> Person {
        guard let change = changes[person.id], change.moment > moment else { return person }
        return Person(user: person.user, connection: change.person.connection)
    }

    /// Whether a change for them is still being saved.
    func isBusy(_ person: Person) -> Bool { busy.contains(person.id) }

    /// Reads both lists again. A failure keeps what is showing.
    ///
    /// - Parameter quietly: Whether to skip the toast when lists already showing can't be refreshed.
    func load(quietly: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        let started = moment
        if phase == .failed { phase = .loading }
        do {
            let answer = try await backend.friendRequests()
            guard generation == loadGeneration else { return }
            lists = answer
            listsMoment = started
            phase = .loaded
        } catch {
            guard generation == loadGeneration else { return }
            if phase != .loaded {
                phase = .failed
            } else if !quietly, !Task.isCancelled {
                toast = .failure("Couldn't refresh your requests — try again")
            }
        }
    }

    /// Does what the person's button says: Add, Requested (cancel) or Accept.
    ///
    /// - Returns: `false` when the request was already gone, so what is on screen should be read again.
    @discardableResult
    func act(on person: Person) async -> Bool {
        switch person.connection {
        case .none:
            await send(to: person)
            return true
        case .requested(let id):
            return await change(person, to: .none, failure: "Couldn't cancel the request — try again") { try await $0.cancelRequest(id) } != .gone
        case .incoming(let id):
            return await accept(person, requestID: id) != .gone
        case .friend:
            return true
        }
    }

    /// Declines someone's request. Nothing tells them.
    func decline(_ person: Person) async {
        guard case .incoming(let id) = person.connection else { return }
        await change(person, to: .none, failure: "Couldn't decline — try again") { try await $0.declineRequest(id) }
    }

    private func accept(_ person: Person, requestID: String) async -> Outcome {
        let outcome = await change(person, to: .friend, failure: "Couldn't accept — try again") { try await $0.acceptRequest(requestID) }
        if outcome == .saved {
            acceptedCount += 1
            toast = .success("You and \(person.user.firstName) are friends")
            capture(.friendRequestAccepted)
        }
        return outcome
    }

    private func send(to person: Person) async {
        guard busy.insert(person.id).inserted else { return }
        defer { busy.remove(person.id) }
        toast = nil
        record(person, .requested(requestID: ""))
        do {
            record(person, .requested(requestID: try await backend.sendRequest(toUserID: person.id)))
            capture(.friendRequestSent)
        } catch FriendRequestFailure.alreadyFriends {
            record(person, .friend)
        } catch FriendRequestFailure.alreadyAsked(let requestID) {
            record(person, .incoming(requestID: requestID))
            await load(quietly: true)
        } catch {
            record(person, person.connection)
            toast = .failure(
                error as? FriendRequestFailure == .rateLimited
                    ? Self.rateLimitedMessage : "Couldn't send the request — try again"
            )
        }
    }

    /// Shows a change, saves it, and takes it back when that fails.
    @discardableResult
    private func change(
        _ person: Person, to connection: FriendConnection, failure: String,
        save: (any FriendRequestsBackend) async throws -> Void
    ) async -> Outcome {
        guard busy.insert(person.id).inserted else { return .ignored }
        defer { busy.remove(person.id) }
        toast = nil
        record(person, connection)
        do {
            try await save(backend)
            record(person, connection)
            return .saved
        } catch FriendRequestFailure.requestGone {
            record(person, .none)
            toast = .failure(Self.goneMessage)
            await load(quietly: true)
            return .gone
        } catch {
            record(person, person.connection)
            toast = .failure(failure)
            return .failed
        }
    }

    private func record(_ person: Person, _ connection: FriendConnection) {
        moment += 1
        changes[person.id] = Change(person: Person(user: person.user, connection: connection), moment: moment)
    }
}
