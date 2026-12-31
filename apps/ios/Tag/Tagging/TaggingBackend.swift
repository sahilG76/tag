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

/// Why a tagging call failed.
enum TaggingError: Error, Equatable {
    case unexpectedResponse
    /// The viewer has no Tag with that id, e.g. it was removed on another device.
    case tagNotFound
    /// One of the boards already holds the most Tags a board can, so nothing was saved.
    case boardFull(boardID: String?)
}

/// The Tag and board calls the Tag button and save sheet make.
@MainActor
protocol TaggingBackend {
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
    /// - Throws: ``TaggingError/boardFull(boardID:)`` when a board has no room for it.
    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag
    /// Replaces the boards a Tag is on.
    ///
    /// - Parameters:
    ///   - tagID: The Tag.
    ///   - boardIDs: Its boards from now on; empty leaves it in Tags only.
    /// - Returns: The saved Tag.
    /// - Throws: ``TaggingError/tagNotFound`` when the viewer has no Tag with that id, and
    ///   ``TaggingError/boardFull(boardID:)`` when a board has no room for it.
    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag
    /// Removes a Tag from Tags and every board. A Tag that is already gone counts as removed.
    ///
    /// - Parameter tagID: The Tag.
    func removeTag(tagID: String) async throws
    /// Creates a board.
    ///
    /// - Parameters:
    ///   - name: The board's name.
    ///   - visibility: Who can see it.
    /// - Returns: The new board.
    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary
}

/// The live ``TaggingBackend`` on the current ``APIStore`` environment.
struct APITaggingBackend: TaggingBackend {
    let api: APIStore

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
        case .unprocessableContent(let refusal):
            throw Self.error(for: try refusal.body.json)
        default:
            throw TaggingError.unexpectedResponse
        }
    }

    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag {
        switch try await api.client.putTagBoards(path: .init(id: tagID), body: .json(.init(boardIds: boardIDs))) {
        case .ok(let ok): return SavedTag(try ok.body.json)
        case .notFound: throw TaggingError.tagNotFound
        case .unprocessableContent(let refusal): throw Self.error(for: try refusal.body.json)
        default: throw TaggingError.unexpectedResponse
        }
    }

    /// Why the API refused to put a Tag on its boards.
    ///
    /// - Parameter refusal: The API's 422 answer.
    /// - Returns: ``TaggingError/boardFull(boardID:)`` for a full board, else ``TaggingError/unexpectedResponse``.
    static func error(for refusal: Components.Schemas.TagError) -> TaggingError {
        refusal.error == .boardFull ? .boardFull(boardID: refusal.boardId) : .unexpectedResponse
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

    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary {
        guard case .created(let created) = try await api.client.postBoard(body: .json(.init(name: name, visibility: visibility))) else {
            throw TaggingError.unexpectedResponse
        }
        return BoardSummary(try created.body.json)
    }
}
