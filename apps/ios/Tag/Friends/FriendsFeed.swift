import APIClient
import DesignTokens
import SwiftUI

/// A friend, as feed cards and their profile show them.
struct Friend: Identifiable, Hashable, Sendable {
    let id: String
    let username: String
    let name: String
    let photoKey: String?
    /// Display only; `nil` when not set.
    let pronouns: String?

    /// The name's first word, as captions use it.
    var firstName: String {
        name.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? name
    }
}

/// A friend's board by id and name, as feed cards and Tag detail mention it.
struct FriendBoardName: Hashable, Sendable {
    let id: String
    let name: String
}

/// One of a friend's Tags on a feed card, with a friends-visible board it is on.
struct FeedItem: Identifiable, Hashable, Sendable {
    /// The friend's Tag.
    let id: String
    let product: ProductCard
    let board: FriendBoardName
}

/// A card in the Friends feed: a friend's latest Tags across their boards (Q4), or a board they shared (Q5).
struct FeedCard: Identifiable, Hashable, Sendable {
    let id: String
    let friend: Friend
    /// The shared board, or `nil` on a friend's own card.
    let sharedBoard: FriendBoardName?
    /// The API's line on a shared-board card, or `nil` on a friend's own card.
    let caption: String?
    /// 1 to 5 Tags.
    var items: [FeedItem]
    /// When the newest Tag was added, or the board was shared.
    let activityAt: Date
    /// Whether it has something new since the viewer's last visit.
    let unread: Bool

    /// The card's line: the API's caption, or `Maya's latest Tags`.
    var title: String {
        caption ?? (items.count == 1 ? "\(friend.firstName)'s latest Tag" : "\(friend.firstName)'s latest Tags")
    }

    /// ``title`` with the friend's and the board's names emphasized and the rest muted.
    var styledTitle: AttributedString {
        var styled = AttributedString(title)
        styled.foregroundColor = Theme.colors.muted
        let names = [
            styled.range(of: friend.firstName),
            sharedBoard.flatMap { styled.range(of: $0.name, options: .backwards) },
        ]
        for range in names.compactMap(\.self) {
            styled[range].foregroundColor = Theme.colors.text
            styled[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return styled
    }

    /// How long ago something happened, as short as `now`, `5m`, `2h`, `1d` or `3w`.
    ///
    /// - Parameters:
    ///   - date: When it happened.
    ///   - now: The current time.
    static func age(of date: Date, now: Date = .now) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        return switch minutes {
        case ..<1: "now"
        case ..<60: "\(minutes)m"
        case ..<(60 * 24): "\(minutes / 60)h"
        case ..<(60 * 24 * 7): "\(minutes / (60 * 24))d"
        default: "\(minutes / (60 * 24 * 7))w"
        }
    }
}

/// A page of the Friends feed.
struct FeedPage: Equatable, Sendable {
    let cards: [FeedCard]
    /// Tells the two empty feeds apart: no friends yet, or friends with no activity.
    let hasFriends: Bool
    /// What to send back once the viewer has seen the feed.
    let asOf: Date
    /// Pass to ``FriendsBackend/feed(after:)`` for the next page; `nil` on the last page.
    let nextCursor: String?
}

/// Where a product on Tag detail was seen: `From Maya's “Weekend market”`.
struct FriendContext: Hashable, Sendable {
    let friend: Friend
    let board: FriendBoardName

    var label: String { "From \(friend.firstName)'s “\(board.name)”" }
}

// MARK: - From the API

extension Friend {
    /// Builds a friend from the API's friend.
    ///
    /// - Parameter friend: A friend from the API.
    init(_ friend: Components.Schemas.Friend) {
        self.init(
            id: friend.value1.id, username: friend.value1.username, name: friend.value1.name,
            photoKey: friend.value1.photoKey, pronouns: friend.value2.pronouns
        )
    }
}

extension FeedCard {
    /// Builds a card from the API's feed card.
    ///
    /// - Parameter card: A feed card from the API.
    init(_ card: Components.Schemas.FeedCard) {
        self.init(
            id: card.id,
            friend: Friend(card.friend),
            sharedBoard: card.board.map { FriendBoardName(id: $0.id, name: $0.name) },
            caption: card.caption,
            items: card.items.map {
                FeedItem(
                    id: $0.tagId, product: ProductCard($0.product),
                    board: FriendBoardName(id: $0.board.id, name: $0.board.name)
                )
            },
            activityAt: card.activityAt,
            unread: card.unread
        )
    }
}
