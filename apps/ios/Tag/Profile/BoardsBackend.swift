import APIClient
import Foundation

/// A page of the viewer's Tags.
struct SavedTagsPage: Equatable, Sendable {
    let tags: [SavedTag]
    /// Pass to ``BoardsBackend/tags(after:)`` for the next page; `nil` on the last page.
    let nextCursor: String?
}

/// A board and all of its Tags, in board order.
struct BoardContents: Equatable, Sendable {
    let board: BoardSummary
    let items: [BoardItem]
}

/// The viewer's Tags and boards that match a profile search.
struct ProfileSearchResults: Equatable, Sendable {
    /// Newest first.
    let tags: [SavedTag]
    /// Most recently changed first.
    let boards: [BoardSummary]

    var isEmpty: Bool { tags.isEmpty && boards.isEmpty }
}

/// What went wrong talking to the boards API.
enum BoardsError: Error, Equatable {
    /// The board is gone or no longer the viewer's.
    case notFound
    /// The board would hold more than 200 Tags.
    case boardFull
    case unexpectedResponse
}

/// The API calls Profile's boards and Tags make.
protocol BoardsBackend: Sendable {
    /// The viewer's boards in the given order.
    func boards(sort: BoardSort) async throws -> [BoardSummary]
    /// Creates an empty board that `visibility` lets others see.
    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary
    /// Renames a board and returns it after the change.
    func rename(_ boardID: String, to name: String) async throws -> BoardSummary
    /// Changes who can see a board and returns it after the change.
    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary
    /// Deletes a board; its Tags stay in Tags.
    func deleteBoard(_ boardID: String) async throws
    /// Moves a board in the Custom order, right after `afterID`, or first when it is `nil`.
    func moveBoard(_ boardID: String, after afterID: String?) async throws
    /// Opens a board with every one of its Tags.
    func board(_ boardID: String) async throws -> BoardContents
    /// Appends Tags to the end of a board and returns how many were added.
    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int
    /// Takes a Tag off a board; it stays in Tags.
    func removeTag(_ tagID: String, from boardID: String) async throws
    /// Moves a Tag within a board, right after `afterID`, or first when it is `nil`.
    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws
    /// One page of the viewer's Tags, newest first.
    func tags(after cursor: String?) async throws -> SavedTagsPage
    /// The viewer's boards and Tags matching a search of 1 to 100 characters.
    func search(_ query: String) async throws -> ProfileSearchResults
}

/// ``BoardsBackend`` over the Tag API.
struct APIBoardsBackend: BoardsBackend {
    let client: Client

    func boards(sort: BoardSort) async throws -> [BoardSummary] {
        let order: Operations.ListMyBoards.Input.Query.SortPayload = sort == .custom ? .custom : .recent
        guard case .ok(let ok) = try await client.listMyBoards(query: .init(sort: order)) else {
            throw BoardsError.unexpectedResponse
        }
        return try ok.body.json.boards.map(BoardSummary.init)
    }

    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary {
        guard case .created(let created) = try await client.postBoard(body: .json(.init(name: name, visibility: visibility))) else {
            throw BoardsError.unexpectedResponse
        }
        return try BoardSummary(created.body.json)
    }

    func rename(_ boardID: String, to name: String) async throws -> BoardSummary {
        try await patch(boardID, with: .init(name: name))
    }

    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary {
        let value: Components.Schemas.PatchBoard.VisibilityPayload = visibility == .friends ? .friends : ._private
        return try await patch(boardID, with: .init(visibility: value))
    }

    private func patch(_ boardID: String, with change: Components.Schemas.PatchBoard) async throws -> BoardSummary {
        switch try await client.patchBoard(path: .init(id: boardID), body: .json(change)) {
        case .ok(let ok): return try BoardSummary(ok.body.json)
        case .notFound: throw BoardsError.notFound
        default: throw BoardsError.unexpectedResponse
        }
    }

    func deleteBoard(_ boardID: String) async throws {
        switch try await client.deleteBoard(path: .init(id: boardID)) {
        case .noContent: return
        case .notFound: throw BoardsError.notFound
        default: throw BoardsError.unexpectedResponse
        }
    }

    func moveBoard(_ boardID: String, after afterID: String?) async throws {
        switch try await client.putBoardPosition(path: .init(id: boardID), body: .json(.init(after: afterID))) {
        case .noContent: return
        case .notFound: throw BoardsError.notFound
        default: throw BoardsError.unexpectedResponse
        }
    }

    func board(_ boardID: String) async throws -> BoardContents {
        var cursor: String?
        var summary: BoardSummary?
        var items: [BoardItem] = []
        repeat {
            switch try await client.getBoard(path: .init(id: boardID), query: .init(cursor: cursor, limit: 100)) {
            case .ok(let ok):
                let page = try ok.body.json
                summary = BoardSummary(page.board.value1)
                items += page.items.map { BoardItem(id: $0.tagId, product: ProductCard($0.product)) }
                cursor = page.nextCursor
            case .notFound:
                throw BoardsError.notFound
            default:
                throw BoardsError.unexpectedResponse
            }
        } while cursor != nil
        guard let summary else { throw BoardsError.unexpectedResponse }
        return BoardContents(board: summary, items: items)
    }

    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int {
        switch try await client.postBoardItems(path: .init(id: boardID), body: .json(.init(tagIds: tagIDs))) {
        case .ok(let ok): return try ok.body.json.added
        case .notFound: throw BoardsError.notFound
        case .unprocessableContent(let failure):
            throw try failure.body.json.error == .boardFull ? BoardsError.boardFull : BoardsError.unexpectedResponse
        default: throw BoardsError.unexpectedResponse
        }
    }

    func removeTag(_ tagID: String, from boardID: String) async throws {
        switch try await client.deleteBoardItem(path: .init(id: boardID, tagId: tagID)) {
        case .noContent: return
        case .notFound: throw BoardsError.notFound
        default: throw BoardsError.unexpectedResponse
        }
    }

    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws {
        let response = try await client.putBoardItemPosition(
            path: .init(id: boardID, tagId: tagID),
            body: .json(.init(after: afterID))
        )
        switch response {
        case .noContent: return
        case .notFound: throw BoardsError.notFound
        default: throw BoardsError.unexpectedResponse
        }
    }

    func tags(after cursor: String?) async throws -> SavedTagsPage {
        guard case .ok(let ok) = try await client.listMyTags(query: .init(cursor: cursor, limit: 100)) else {
            throw BoardsError.unexpectedResponse
        }
        let page = try ok.body.json
        return SavedTagsPage(tags: page.tags.map(SavedTag.init), nextCursor: page.nextCursor)
    }

    func search(_ query: String) async throws -> ProfileSearchResults {
        guard case .ok(let ok) = try await client.searchMyProfile(query: .init(q: query)) else {
            throw BoardsError.unexpectedResponse
        }
        let found = try ok.body.json
        return ProfileSearchResults(tags: found.tags.map(SavedTag.init), boards: found.boards.map(BoardSummary.init))
    }
}
