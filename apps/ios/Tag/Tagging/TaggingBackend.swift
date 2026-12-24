import APIClient
import Foundation

/// Where a product was tagged from, sent with `POST /v1/tags` and to analytics.
enum TagSource: String, Sendable {
    case explore
    case search
    case feed
    case friendBoard = "friend_board"
    case detail
}

/// One of the viewer's boards as the save sheet lists it.
struct BoardChoice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// The board's first cover photo, for the row's thumbnail.
    let cover: ProductImage?
}

/// The viewer's Tag of one product: its id and the boards it is on.
struct SavedTag: Equatable, Sendable {
    let id: String
    let productID: String
    let boardIDs: [String]
}

/// Why a tagging call failed.
enum TaggingError: Error, Equatable {
    case unexpectedResponse
    /// The viewer has no Tag with that id, e.g. it was removed on another device.
    case tagNotFound
}

/// The Tag and board calls the Tag button and save sheet make.
@MainActor
protocol TaggingBackend {
    /// The viewer's boards, most recently changed first.
    func boards() async throws -> [BoardChoice]
    /// Finds the viewer's Tag of a product by paging through their Tags.
    ///
    /// - Parameter productID: The product.
    /// - Returns: The Tag, or `nil` when the viewer hasn't tagged it.
    func savedTag(productID: String) async throws -> SavedTag?
    /// Tags a product onto boards, or into Tags only when `boardIDs` is empty.
    ///
    /// A product the viewer already tagged keeps its boards: Skip leaves them as they are, and picked boards are added to them.
    ///
    /// - Parameters:
    ///   - productID: The product.
    ///   - boardIDs: The boards to put it on.
    ///   - source: Where it was tagged from.
    /// - Returns: The saved Tag.
    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag
    /// Replaces the boards a Tag is on.
    ///
    /// - Parameters:
    ///   - tagID: The Tag.
    ///   - boardIDs: Its boards from now on; empty leaves it in Tags only.
    /// - Returns: The saved Tag.
    /// - Throws: ``TaggingError/tagNotFound`` when the viewer has no Tag with that id.
    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag
    /// Removes a Tag from Tags and every board. A Tag that is already gone counts as removed.
    ///
    /// - Parameter tagID: The Tag.
    func removeTag(tagID: String) async throws
    /// Creates a private board.
    ///
    /// - Parameter name: The board's name.
    /// - Returns: The new board.
    func createBoard(name: String) async throws -> BoardChoice
}

/// The live ``TaggingBackend`` on the current ``APIStore`` environment.
struct APITaggingBackend: TaggingBackend {
    let api: APIStore

    func boards() async throws -> [BoardChoice] {
        guard case .ok(let ok) = try await api.client.listMyBoards() else { throw TaggingError.unexpectedResponse }
        return try ok.body.json.boards.map(BoardChoice.init)
    }

    func savedTag(productID: String) async throws -> SavedTag? {
        var cursor: String?
        repeat {
            guard case .ok(let ok) = try await api.client.listMyTags(query: .init(cursor: cursor, limit: 100)) else {
                throw TaggingError.unexpectedResponse
            }
            let page = try ok.body.json
            if let tag = page.tags.first(where: { $0.product.id == productID }) { return SavedTag(tag) }
            cursor = page.nextCursor
        } while cursor != nil
        return nil
    }

    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag {
        let body = Components.Schemas.PostTag(
            boardIds: boardIDs, productId: productID, source: .init(rawValue: source.rawValue) ?? .explore
        )
        switch try await api.client.postTag(body: .json(body)) {
        case .created(let created):
            return SavedTag(try created.body.json)
        case .conflict(let conflict):
            let tagID = try conflict.body.json.tagId
            guard let existing = try await savedTag(productID: productID) else {
                return try await setBoards(tagID: tagID, boardIDs: boardIDs)
            }
            let merged = Self.merge(existing: existing.boardIDs, picked: boardIDs)
            guard merged != existing.boardIDs else { return existing }
            return try await setBoards(tagID: existing.id, boardIDs: merged)
        default:
            throw TaggingError.unexpectedResponse
        }
    }

    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag {
        switch try await api.client.putTagBoards(path: .init(id: tagID), body: .json(.init(boardIds: boardIDs))) {
        case .ok(let ok): return SavedTag(try ok.body.json)
        case .notFound: throw TaggingError.tagNotFound
        default: throw TaggingError.unexpectedResponse
        }
    }

    /// The boards a Tag ends up on when the product was tagged already: its own boards, then each picked one it lacks.
    ///
    /// - Parameters:
    ///   - existing: The boards the Tag is on.
    ///   - picked: The boards picked in the save sheet; empty for Skip.
    /// - Returns: `existing` followed by the picked boards not in it.
    static func merge(existing: [String], picked: [String]) -> [String] {
        existing + picked.filter { !existing.contains($0) }
    }

    func removeTag(tagID: String) async throws {
        switch try await api.client.deleteTag(path: .init(id: tagID)) {
        case .noContent, .notFound: return
        default: throw TaggingError.unexpectedResponse
        }
    }

    func createBoard(name: String) async throws -> BoardChoice {
        guard case .created(let created) = try await api.client.postBoard(body: .json(.init(name: name))) else {
            throw TaggingError.unexpectedResponse
        }
        return BoardChoice(try created.body.json)
    }
}

extension BoardChoice {
    init(_ board: Components.Schemas.Board) {
        self.init(
            id: board.id,
            name: board.name,
            cover: board.cover.first.map { ProductImage(key: $0.key, width: $0.width, height: $0.height, blurhash: $0.blurhash) }
        )
    }
}

extension SavedTag {
    init(_ tag: Components.Schemas.Tag) {
        self.init(id: tag.id, productID: tag.product.id, boardIDs: tag.boards.map(\.id))
    }
}
