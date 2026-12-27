import Foundation
import Observation

/// The viewer's friend requests both ways, and every change to them.
///
/// Friend requests, Add friends and the empty feed all read from it, so they can't disagree. A change shows at once
/// and outranks any list or search that answers while it is being saved, or was asked for before it was confirmed.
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
    static let personNotFoundMessage = "This person isn't available"
    static let sendFailedMessage = "Couldn't send the request — try again"
    static let rateLimitedMessage = "Too many requests for now. Try again later."

    private(set) var phase: Phase = .loading
    /// How many friendships the app has learned of here, so the feed knows to refresh.
    private(set) var friendshipCount = 0
    /// Whether the viewer is known to have a friend.
    private(set) var hasFriends = false
    private(set) var toast: TagStore.Toast?

    /// What asking the owner of an invite code led to.
    enum InviteAnswer: Equatable {
        /// A request is open between them, either way.
        case open(Friend)
        case alreadyFriends
        /// The code doesn't work.
        case notFound
        case failed
    }

    private enum Outcome {
        case saved
        case failed
        case gone
        /// The request was already gone because they're friends.
        case alreadyFriends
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
    /// People who couldn't be found, with the moment that was learned.
    private var missing: [String: Int] = [:]
    /// Counts changes. What was asked for at a lower moment is older than a change.
    private(set) var moment = 0

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var buttonChanged: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private let tapPause: Duration
    @ObservationIgnored private let backend: any FriendRequestsBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent) -> Void

    /// - Parameters:
    ///   - backend: The friend request API.
    ///   - tapPause: How long taps are ignored after a person's button changes, so a double tap can't undo the first.
    ///   - capture: Sends an analytics event, always without properties.
    init(
        backend: any FriendRequestsBackend,
        tapPause: Duration = .seconds(1),
        capture: @escaping @MainActor (AnalyticsEvent) -> Void = { Analytics.capture($0) }
    ) {
        self.backend = backend
        self.tapPause = tapPause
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
            .filter { outranks($0, answerFrom: listsMoment) && !listed.contains($0.person.id) }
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
        guard let change = changes[person.id], outranks(change, answerFrom: moment) else { return person }
        return Person(user: person.user, connection: change.person.connection)
    }

    /// Whether they turned out not to exist after they were asked for.
    func isMissing(_ person: Person, asOf moment: Int) -> Bool {
        missing[person.id].map { $0 > moment } ?? false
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

    /// Asks whether the viewer has friends, for ``hasFriends``. A failure leaves it as it was.
    func checkFriends() async {
        if let friends = try? await backend.friends(), !friends.isEmpty { hasFriends = true }
    }

    /// Notes anyone in a search answer who has become a friend since their request was last read.
    ///
    /// - Parameters:
    ///   - people: The people as the API answered.
    ///   - moment: ``moment`` when the search started.
    func learn(from people: [Person], asOf moment: Int) {
        let open = Set((incoming + outgoing).map(\.id))
        for person in people where open.contains(person.id) && current(person, asOf: moment).connection == .friend {
            becomeFriends(with: person)
        }
    }

    /// Does what the person's button says: Add, Requested (cancel) or Accept.
    ///
    /// A tap right after the button changed does nothing.
    ///
    /// - Returns: `false` when the request was already gone, so what is on screen should be read again.
    @discardableResult
    func act(on person: Person) async -> Bool {
        if let changed = buttonChanged[person.id], changed.duration(to: .now) < tapPause { return true }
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

    /// Asks whoever shared an invite, before the viewer knows their account.
    ///
    /// - Parameter code: The invite's code.
    /// - Returns: Who they are once a request is open, or why there is none.
    func ask(inviteCode code: String) async -> InviteAnswer {
        toast = nil
        do {
            let (user, request) = try await backend.sendRequest(inviteCode: code)
            settle(Person(user: user, connection: .none), .requested(requestID: request.id))
            if request.isNew { capture(.friendRequestSent) }
            return .open(user)
        } catch FriendRequestFailure.alreadyFriends {
            friendshipCount += 1
            hasFriends = true
            return .alreadyFriends
        } catch FriendRequestFailure.personNotFound {
            toast = .failure(Self.personNotFoundMessage)
            return .notFound
        } catch FriendRequestFailure.alreadyAsked(let requestID) {
            await load(quietly: true)
            if let sender = incoming.first(where: { $0.connection == .incoming(requestID: requestID) }) { return .open(sender.user) }
            toast = .failure(Self.sendFailedMessage)
            return .failed
        } catch {
            toast = .failure(Self.message(forSending: error))
            return .failed
        }
    }

    private static func message(forSending error: any Error) -> String {
        error as? FriendRequestFailure == .rateLimited ? rateLimitedMessage : sendFailedMessage
    }

    private func accept(_ person: Person, requestID: String) async -> Outcome {
        let outcome = await change(person, to: .friend, failure: "Couldn't accept — try again") { try await $0.acceptRequest(requestID) }
        if outcome == .saved {
            becomeFriends(with: person)
            toast = .success(Self.friendsMessage(person))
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
            let request = try await backend.sendRequest(toUserID: person.id)
            settle(person, .requested(requestID: request.id))
            if request.isNew { capture(.friendRequestSent) }
        } catch FriendRequestFailure.alreadyFriends {
            becomeFriends(with: person)
            toast = .success(Self.friendsMessage(person))
        } catch FriendRequestFailure.personNotFound {
            record(person, .none)
            missing[person.id] = moment
            toast = .failure(Self.personNotFoundMessage)
        } catch FriendRequestFailure.alreadyAsked(let requestID) {
            settle(person, .incoming(requestID: requestID))
            await load(quietly: true)
        } catch {
            record(person, person.connection)
            toast = .failure(Self.message(forSending: error))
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
            settle(person, connection)
            return .saved
        } catch FriendRequestFailure.requestGone {
            guard let friends = try? await backend.friends() else {
                record(person, person.connection)
                toast = .failure(failure)
                return .failed
            }
            if friends.contains(where: { $0.id == person.id }) {
                becomeFriends(with: person)
                toast = .success(Self.friendsMessage(person))
                return .alreadyFriends
            }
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

    private static func friendsMessage(_ person: Person) -> String {
        "You and \(person.user.firstName) are friends"
    }

    private func outranks(_ change: Change, answerFrom moment: Int) -> Bool {
        change.moment > moment || busy.contains(change.person.id)
    }

    private func becomeFriends(with person: Person) {
        settle(person, .friend)
        friendshipCount += 1
        hasFriends = true
    }

    /// Records a confirmed change, which also changes the person's button.
    private func settle(_ person: Person, _ connection: FriendConnection) {
        record(person, connection)
        buttonChanged[person.id] = .now
    }

    private func record(_ person: Person, _ connection: FriendConnection) {
        moment += 1
        changes[person.id] = Change(person: Person(user: person.user, connection: connection), moment: moment)
    }
}
