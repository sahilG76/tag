import APIClient
import Foundation

/// A friend's profile: who they are and the boards friends can see.
struct FriendProfile: Equatable, Sendable {
    let friend: Friend
    let boards: [BoardSummary]
}

/// Why a friends call failed.
enum FriendsError: Error, Equatable {
    /// The viewer may not see it, whatever the reason: a private or deleted board, or someone who isn't a friend.
    case notAvailable
    case unexpectedResponse
}

/// The API calls the Friends feed, a friend's profile and a friend's board make.
protocol FriendsBackend: Sendable {
    /// One page of the Friends feed, newest first; `nil` for the first page.
    func feed(after cursor: String?) async throws -> FeedPage
    /// Records that the viewer saw the feed, with the page's ``FeedPage/asOf`` unchanged.
    func markFeedSeen(asOf: Date) async throws
    /// Every friend of the viewer.
    func friends() async throws -> [Friend]
    /// Opens a friend's profile.
    ///
    /// - Throws: ``FriendsError/notAvailable`` for anyone who isn't a friend now.
    func profile(username: String) async throws -> FriendProfile
    /// Ends a friendship, silently for the other person. Succeeds when there was none.
    func unfriend(userID: String) async throws
    /// Opens a friend's board with every one of its Tags.
    ///
    /// - Throws: ``FriendsError/notAvailable`` when the viewer may not see it now.
    func board(_ boardID: String) async throws -> BoardContents
}

/// ``FriendsBackend`` over the Tag API.
struct APIFriendsBackend: FriendsBackend {
    let client: Client

    func feed(after cursor: String?) async throws -> FeedPage {
        guard case .ok(let ok) = try await client.getFeed(query: .init(cursor: cursor)) else {
            throw FriendsError.unexpectedResponse
        }
        let page = try ok.body.json
        return FeedPage(
            cards: page.cards.map(FeedCard.init), hasFriends: page.hasFriends, asOf: page.asOf, nextCursor: page.nextCursor
        )
    }

    func markFeedSeen(asOf: Date) async throws {
        guard case .noContent = try await client.postFeedSeen(body: .json(.init(asOf: asOf))) else {
            throw FriendsError.unexpectedResponse
        }
    }

    func friends() async throws -> [Friend] {
        guard case .ok(let ok) = try await client.getFriends() else { throw FriendsError.unexpectedResponse }
        return try ok.body.json.friends.map(Friend.init)
    }

    func profile(username: String) async throws -> FriendProfile {
        switch try await client.getUserProfile(path: .init(username: username)) {
        case .ok(let ok):
            let profile = try ok.body.json
            guard profile.value2.connection == .friend else { throw FriendsError.notAvailable }
            return FriendProfile(
                friend: Friend(
                    id: profile.value1.id, username: profile.value1.username, name: profile.value1.name,
                    photoKey: profile.value1.photoKey, pronouns: profile.value2.pronouns
                ),
                boards: profile.value2.boards.map(BoardSummary.init)
            )
        case .notFound: throw FriendsError.notAvailable
        default: throw FriendsError.unexpectedResponse
        }
    }

    func unfriend(userID: String) async throws {
        guard case .noContent = try await client.deleteFriend(path: .init(userId: userID)) else {
            throw FriendsError.unexpectedResponse
        }
    }

    func board(_ boardID: String) async throws -> BoardContents {
        do {
            return try await APIBoardsBackend(client: client).board(boardID)
        } catch BoardsError.notFound {
            throw FriendsError.notAvailable
        }
    }
}
