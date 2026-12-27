import APIClient
import Foundation

/// How the viewer stands to someone.
enum FriendConnection: Hashable, Sendable {
    case none
    /// The viewer asked them. A silent decline still shows as this.
    case requested(requestID: String)
    /// They asked the viewer.
    case incoming(requestID: String)
    case friend
}

/// Someone in username search, or on either side of a friend request.
struct Person: Identifiable, Hashable, Sendable {
    let user: Friend
    let connection: FriendConnection

    var id: String { user.id }
}

/// The viewer's open friend requests, newest first.
struct FriendRequestLists: Equatable, Sendable {
    let incoming: [Person]
    let outgoing: [Person]
}

/// The open request that asking someone led to.
struct SentRequest: Equatable, Sendable {
    let id: String
    /// Whether this call sent it, rather than an earlier one.
    let isNew: Bool
}

/// Whoever shared an invite, as anyone with its code may see them.
struct Inviter: Equatable, Sendable {
    let name: String
    let photoKey: String?
}

/// Why a friend request, invite or username search call failed.
enum FriendRequestFailure: Error, Equatable {
    /// The request was already answered or cancelled; the API doesn't say which.
    case requestGone
    case alreadyFriends
    /// Nobody to ask: their profile is gone.
    case personNotFound
    /// They asked the viewer first.
    case alreadyAsked(requestID: String)
    case rateLimited
    case unexpectedResponse
}

/// The API calls Friend requests, Add friends, invites and username search make.
protocol FriendRequestsBackend: Sendable {
    /// Every open request, both ways.
    func friendRequests() async throws -> FriendRequestLists
    /// Asks someone to be friends.
    ///
    /// - Throws: ``FriendRequestFailure`` when they're already friends, asked first, can't be found, or there were too
    ///   many requests.
    func sendRequest(toUserID userID: String) async throws -> SentRequest
    /// Asks whoever shared an invite to be friends.
    ///
    /// - Returns: Who they are, and the open request.
    /// - Throws: ``FriendRequestFailure``, as when asking by user id.
    func sendRequest(inviteCode: String) async throws -> (user: Friend, request: SentRequest)
    /// The viewer's own invite code, always the same one.
    func inviteCode() async throws -> String
    /// Who an invite is from.
    ///
    /// - Throws: ``FriendRequestFailure/personNotFound`` when the code doesn't work.
    func inviter(code: String) async throws -> Inviter
    /// Takes back a request the viewer sent.
    func cancelRequest(_ requestID: String) async throws
    /// Accepts a request sent to the viewer.
    func acceptRequest(_ requestID: String) async throws
    /// Declines a request sent to the viewer, silently for its sender.
    func declineRequest(_ requestID: String) async throws
    /// Every friend of the viewer.
    func friends() async throws -> [Friend]
    /// People whose username starts with the text, best match first.
    func searchPeople(_ username: String) async throws -> [Person]
}

extension APIFriendsBackend: FriendRequestsBackend {
    func friendRequests() async throws -> FriendRequestLists {
        guard case .ok(let ok) = try await client.getFriendRequests() else { throw FriendRequestFailure.unexpectedResponse }
        let lists = try ok.body.json
        return FriendRequestLists(
            incoming: lists.incoming.map { Person(user: Friend($0.user.value1), connection: .incoming(requestID: $0.id)) },
            outgoing: lists.outgoing.map { Person(user: Friend($0.user.value1), connection: .requested(requestID: $0.id)) }
        )
    }

    func sendRequest(toUserID userID: String) async throws -> SentRequest {
        try await send(.init(userId: userID)).request
    }

    func sendRequest(inviteCode: String) async throws -> (user: Friend, request: SentRequest) {
        try await send(.init(inviteCode: inviteCode))
    }

    func inviteCode() async throws -> String {
        switch try await client.postInvite() {
        case .ok(let ok): return try ok.body.json.code
        case .tooManyRequests: throw FriendRequestFailure.rateLimited
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    func inviter(code: String) async throws -> Inviter {
        switch try await client.getInvite(path: .init(code: code)) {
        case .ok(let ok):
            let inviter = try ok.body.json
            return Inviter(name: inviter.name, photoKey: inviter.photoKey)
        case .notFound: throw FriendRequestFailure.personNotFound
        case .tooManyRequests: throw FriendRequestFailure.rateLimited
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    private func send(_ target: Components.Schemas.PostFriendRequest) async throws -> (user: Friend, request: SentRequest) {
        switch try await client.postFriendRequest(body: .json(target)) {
        case .ok(let ok):
            let request = try ok.body.json
            return (Friend(request.user.value1), SentRequest(id: request.id, isNew: false))
        case .created(let created):
            let request = try created.body.json
            return (Friend(request.user.value1), SentRequest(id: request.id, isNew: true))
        case .notFound: throw FriendRequestFailure.personNotFound
        case .tooManyRequests: throw FriendRequestFailure.rateLimited
        case .conflict(let conflict):
            let error = try conflict.body.json
            if error.error == .alreadyFriends { throw FriendRequestFailure.alreadyFriends }
            if let requestID = error.requestId { throw FriendRequestFailure.alreadyAsked(requestID: requestID) }
            throw FriendRequestFailure.unexpectedResponse
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    func cancelRequest(_ requestID: String) async throws {
        switch try await client.cancelFriendRequest(path: .init(id: requestID)) {
        case .noContent: return
        case .notFound: throw FriendRequestFailure.requestGone
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    func acceptRequest(_ requestID: String) async throws {
        switch try await client.acceptFriendRequest(path: .init(id: requestID)) {
        case .ok: return
        case .notFound: throw FriendRequestFailure.requestGone
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    func declineRequest(_ requestID: String) async throws {
        switch try await client.declineFriendRequest(path: .init(id: requestID)) {
        case .noContent: return
        case .notFound: throw FriendRequestFailure.requestGone
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }

    func searchPeople(_ username: String) async throws -> [Person] {
        switch try await client.searchUsers(query: .init(q: username)) {
        case .ok(let ok): return try ok.body.json.users.compactMap(Person.init)
        case .tooManyRequests: throw FriendRequestFailure.rateLimited
        default: throw FriendRequestFailure.unexpectedResponse
        }
    }
}

extension Friend {
    /// Creates someone from the API's card, which has no pronouns.
    init(_ card: Components.Schemas.UserCard) {
        self.init(id: card.id, username: card.username, name: card.name, photoKey: card.photoKey, pronouns: nil)
    }
}

extension Person {
    /// Creates someone from a search result, or `nil` when an open request comes without its id.
    init?(_ result: Components.Schemas.UserSearchResult) {
        let connection: FriendConnection
        switch (result.value2.connection, result.value2.requestId) {
        case (.none, _): connection = .none
        case (.friend, _): connection = .friend
        case (.requested, let id?): connection = .requested(requestID: id)
        case (.incoming, let id?): connection = .incoming(requestID: id)
        default: return nil
        }
        self.init(user: Friend(result.value1), connection: connection)
    }
}
