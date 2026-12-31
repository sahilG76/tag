import APIClient
import Foundation

/// Who can see a board: only its owner, or the owner's friends too.
enum BoardVisibility: String, CaseIterable, Hashable, Sendable {
    case `private`
    case friends

    /// The other visibility, which the friends ↔ lock button switches to.
    var toggled: BoardVisibility {
        self == .private ? .friends : .private
    }

    /// The word under a board card: `Private` or `Friends`.
    var cardLabel: String {
        self == .private ? "Private" : "Friends"
    }

    /// The line under a board's name in its header: `private` or `friends can see`.
    var headerLabel: String {
        self == .private ? "private" : "friends can see"
    }

    /// The line under the Private | Friends choice for a new board.
    var choiceCaption: String {
        switch self {
        case .private: "Only you can see it. You can change this anytime."
        case .friends: "Your friends can see it. You can change this anytime."
        }
    }

    /// The toast after switching a board to this visibility.
    ///
    /// - Parameter boardName: The board's name.
    /// - Returns: e.g. `Summer linen is visible to friends.`
    func toast(boardName: String) -> String {
        switch self {
        case .friends: "\(boardName) is visible to friends."
        case .private: "\(boardName) is private — only you can see it."
        }
    }

    /// What VoiceOver says for the friends ↔ lock button.
    var toggleAccessibilityLabel: String {
        self == .private ? "Private — make visible to friends" : "Visible to friends — make private"
    }

    /// The SF Symbol for this visibility.
    var symbolName: String {
        self == .private ? "lock" : "person.2"
    }
}

/// The order of boards on Profile (Q14): most recently changed first, or the owner's own order.
enum BoardSort: String, CaseIterable, Identifiable, Sendable {
    case recent
    case custom

    var id: Self { self }

    /// The name shown in the sort menu.
    var title: String {
        self == .recent ? "Recent" : "Custom"
    }
}

/// One of the viewer's boards, as a board card and a board's header show it.
struct BoardSummary: Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var visibility: BoardVisibility
    var tagCount: Int
    /// The main photos of the board's first 3 Tags, for the cover collage.
    var cover: [ProductImage]

    /// `1 Tag` or `7 Tags`.
    var countLabel: String {
        tagCount == 1 ? "1 Tag" : "\(tagCount) Tags"
    }

    /// The line under a board card: e.g. `7 Tags · Friends`.
    var cardCaption: String {
        "\(countLabel) · \(visibility.cardLabel)"
    }
}

extension BoardSummary {
    /// Builds a board from the API's board.
    ///
    /// - Parameter board: A board from the API.
    init(_ board: Components.Schemas.Board) {
        self.init(
            id: board.id,
            name: board.name,
            visibility: board.visibility == .friends ? .friends : .private,
            tagCount: board.tagCount,
            cover: board.cover.map(ProductImage.init)
        )
    }
}

/// One of the viewer's Tags, with the boards it is on.
struct SavedTag: Identifiable, Hashable, Sendable {
    let id: String
    let product: ProductCard
    /// The names of the boards it is on, first added first.
    let boardNames: [String]
    /// The ids of the boards it is on.
    let boardIDs: [String]

    /// The product's id.
    var productID: String { product.id }

    /// Where the Tag lives: `In Summer linen`, `In 2 boards` or `Not on a board`.
    var whereLabel: String {
        switch boardNames.count {
        case 0: "Not on a board"
        case 1: "In \(boardNames[0])"
        default: "In \(boardNames.count) boards"
        }
    }
}

extension Components.Schemas.PostBoard {
    /// Builds the API's request for a new board.
    ///
    /// - Parameters:
    ///   - name: The board's name.
    ///   - visibility: Who can see it.
    init(name: String, visibility: BoardVisibility) {
        self.init(name: name, visibility: visibility == .friends ? .friends : ._private)
    }
}

extension SavedTag {
    /// Builds a Tag from the API's Tag.
    ///
    /// - Parameter tag: A Tag from the API.
    init(_ tag: Components.Schemas.Tag) {
        self.init(
            id: tag.id,
            product: ProductCard(tag.product),
            boardNames: tag.boards.map(\.name),
            boardIDs: tag.boards.map(\.id)
        )
    }
}

/// A Tag on a board, in board order.
struct BoardItem: Identifiable, Hashable, Sendable {
    /// The Tag's id, which identifies it on the board.
    let id: String
    let product: ProductCard
}

extension ProductImage {
    /// Builds a photo from the API's product image.
    ///
    /// - Parameter image: A product image from the API.
    init(_ image: Components.Schemas.ProductImage) {
        self.init(key: image.key, width: image.width, height: image.height, blurhash: image.blurhash)
    }
}
