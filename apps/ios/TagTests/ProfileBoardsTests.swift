import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

private func product(_ id: String) -> ProductCard {
    ProductCard(id: "p-\(id)", title: "Product \(id)", store: "Field Supply", price: "$68.00", image: nil, available: true)
}

private func summary(_ id: String = "b1", name: String = "Summer linen", visibility: BoardVisibility = .private, count: Int = 0) -> BoardSummary {
    BoardSummary(id: id, name: name, visibility: visibility, tagCount: count, cover: [])
}

private func tag(_ id: String, boards: [(String, String)] = []) -> SavedTag {
    SavedTag(id: id, product: product(id), boardNames: boards.map(\.1), boardIDs: boards.map(\.0))
}

private func isolatedDefaults() -> UserDefaults {
    let name = "ProfileBoardsTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// A ``BoardsBackend`` that records calls and fails on request.
private final class FakeBackend: BoardsBackend, @unchecked Sendable {
    var boardList: [BoardSummary] = []
    var contents: BoardContents?
    var tagPages: [SavedTagsPage] = []
    var failVisibility = false
    var failRemove = false
    var moveTagFailures = 0
    var failMoveBoard = false
    private(set) var movedTags: [(String, String?)] = []
    private(set) var movedBoards: [(String, String?)] = []
    private(set) var moveTagCalls = 0

    func boards(sort: BoardSort) async throws -> [BoardSummary] { boardList }

    func createBoard(name: String) async throws -> BoardSummary { summary("new", name: name) }

    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary {
        if failVisibility { throw Failed() }
        var updated = summary(boardID)
        updated.visibility = visibility
        return updated
    }

    func moveBoard(_ boardID: String, after afterID: String?) async throws {
        if failMoveBoard { throw Failed() }
        movedBoards.append((boardID, afterID))
    }

    func board(_ boardID: String) async throws -> BoardContents {
        guard let contents else { throw BoardsError.notFound }
        return contents
    }

    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int { tagIDs.count }

    func removeTag(_ tagID: String, from boardID: String) async throws {
        if failRemove { throw Failed() }
    }

    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws {
        moveTagCalls += 1
        if moveTagCalls <= moveTagFailures { throw Failed() }
        movedTags.append((tagID, afterID))
    }

    func tags(after cursor: String?) async throws -> SavedTagsPage {
        guard !tagPages.isEmpty else { return SavedTagsPage(tags: [], nextCursor: nil) }
        return tagPages.removeFirst()
    }
}

@Suite struct ProfileLabelTests {
    @Test func whereATagLives() {
        #expect(tag("a").whereLabel == "Not on a board")
        #expect(tag("a", boards: [("b1", "Summer linen")]).whereLabel == "In Summer linen")
        #expect(tag("a", boards: [("b1", "Summer linen"), ("b2", "Desk setup")]).whereLabel == "In 2 boards")
    }

    @Test func boardCardCaption() {
        #expect(summary(visibility: .friends, count: 7).cardCaption == "7 Tags · Friends")
        #expect(summary(count: 1).cardCaption == "1 Tag · Private")
    }

    @Test func visibilityToasts() {
        #expect(BoardVisibility.friends.toast(boardName: "Summer linen") == "Summer linen is visible to friends.")
        #expect(BoardVisibility.private.toast(boardName: "Summer linen") == "Summer linen is private — only you can see it.")
    }

    @Test func boardLink() {
        #expect(BoardLink.url(boardID: "b1", base: nil) == nil)
        #expect(BoardLink.url(boardID: "b1", base: URL(string: "https://tag.example")!)?.absoluteString == "https://tag.example/b/b1")
    }
}

@MainActor
@Suite struct BoardModelTests {
    private func loadedModel(_ backend: FakeBackend, items: [String]) async -> BoardModel {
        let initial = summary(count: items.count)
        backend.contents = BoardContents(board: initial, items: items.map { BoardItem(id: $0, product: product($0)) })
        let model = BoardModel(board: initial, backend: backend, sharePrompt: SharePrompt(defaults: isolatedDefaults()), retryDelay: .zero)
        await model.load()
        return model
    }

    @Test func movingForwardPlacesItAfterTheTarget() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])

        await model.move("a", onto: "c")

        #expect(model.items.map(\.id) == ["b", "c", "a", "d"])
        #expect(backend.movedTags.map(\.0) == ["a"])
        #expect(backend.movedTags.map(\.1) == ["c"])
    }

    @Test func movingBackPlacesItBeforeTheTarget() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])

        await model.move("d", onto: "a")

        #expect(model.items.map(\.id) == ["d", "a", "b", "c"])
        #expect(backend.movedTags.map(\.1) == [nil])
    }

    @Test func aReorderIsRetriedBeforeItFails() async {
        let backend = FakeBackend()
        backend.moveTagFailures = 1
        let model = await loadedModel(backend, items: ["a", "b"])

        await model.move("a", onto: "b")

        #expect(backend.moveTagCalls == 2)
        #expect(model.toast == nil)
    }

    @Test func repeatedReorderFailuresKeepTheLocalOrderAndShowAToast() async {
        let backend = FakeBackend()
        backend.moveTagFailures = BoardModel.reorderAttempts
        let model = await loadedModel(backend, items: ["a", "b"])

        await model.move("a", onto: "b")

        #expect(model.items.map(\.id) == ["b", "a"])
        #expect(model.toast?.kind == .failure)
    }

    @Test func aFailedRemoveGoesBack() async {
        let backend = FakeBackend()
        backend.failRemove = true
        let model = await loadedModel(backend, items: ["a", "b", "c"])

        await model.remove("b")

        #expect(model.items.map(\.id) == ["a", "b", "c"])
        #expect(model.board.tagCount == 3)
        #expect(model.toast?.kind == .failure)
    }

    @Test func switchingVisibilityShowsItsToast() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a"])

        await model.toggleVisibility()

        #expect(model.board.visibility == .friends)
        #expect(model.toast?.message == "Summer linen is visible to friends.")
    }

    @Test func aFailedVisibilitySwitchGoesBack() async {
        let backend = FakeBackend()
        backend.failVisibility = true
        let model = await loadedModel(backend, items: ["a"])

        await model.toggleVisibility()

        #expect(model.board.visibility == .private)
        #expect(model.toast?.kind == .failure)
    }

    @Test func aMissingBoardIsGone() async {
        let backend = FakeBackend()
        let model = BoardModel(board: summary(), backend: backend, retryDelay: .zero)

        await model.load()

        #expect(model.phase == .gone)
    }

    @Test func theFirstTagsInAPrivateBoardOfferToShareOnce() async {
        let backend = FakeBackend()
        let defaults = isolatedDefaults()
        let empty = summary()
        backend.contents = BoardContents(board: empty, items: [])
        let model = BoardModel(board: empty, backend: backend, sharePrompt: SharePrompt(defaults: defaults), retryDelay: .zero)
        await model.load()
        backend.contents = BoardContents(board: summary(count: 2), items: [BoardItem(id: "a", product: product("a")), BoardItem(id: "b", product: product("b"))])

        await model.add(["a", "b"])

        #expect(model.toast?.message == "Added 2 Tags")
        #expect(model.offersShare)

        let second = BoardModel(board: empty, backend: backend, sharePrompt: SharePrompt(defaults: defaults), retryDelay: .zero)
        await second.add(["a"])
        #expect(!second.offersShare)
    }
}

@MainActor
@Suite struct BoardsModelTests {
    @Test func aFailedVisibilitySwitchGoesBack() async {
        let backend = FakeBackend()
        backend.boardList = [summary("b1"), summary("b2", name: "Desk setup")]
        backend.failVisibility = true
        let model = BoardsModel(backend: backend)
        await model.load(sort: .recent)

        await model.toggleVisibility(of: "b2")

        #expect(model.boards[1].visibility == .private)
        #expect(model.toast?.kind == .failure)
    }

    @Test func movingABoardSendsTheBoardBeforeIt() async {
        let backend = FakeBackend()
        backend.boardList = ["a", "b", "c"].map { summary($0) }
        let model = BoardsModel(backend: backend)
        await model.load(sort: .custom)

        await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        #expect(model.boards.map(\.id) == ["b", "c", "a"])
        #expect(backend.movedBoards.map(\.0) == ["a"])
        #expect(backend.movedBoards.map(\.1) == ["c"])
    }

    @Test func aFailedBoardMoveGoesBack() async {
        let backend = FakeBackend()
        backend.boardList = ["a", "b", "c"].map { summary($0) }
        backend.failMoveBoard = true
        let model = BoardsModel(backend: backend)
        await model.load(sort: .custom)

        await model.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)

        #expect(model.boards.map(\.id) == ["a", "b", "c"])
        #expect(model.toast?.kind == .failure)
    }

    @Test func aNewBoardGoesFirst() async {
        let backend = FakeBackend()
        backend.boardList = [summary("b1")]
        let model = BoardsModel(backend: backend)
        await model.load(sort: .recent)

        let created = await model.create(name: "Spring trip")

        #expect(created?.name == "Spring trip")
        #expect(model.boards.first?.name == "Spring trip")
    }
}

@MainActor
@Suite struct AddTagsModelTests {
    @Test func picksOnlyTagsNotOnTheBoardMatchingTheSearch() async {
        let backend = FakeBackend()
        let linen = SavedTag(
            id: "t1",
            product: ProductCard(id: "p1", title: "Linen shirt", store: "Field Supply", price: nil, image: nil, available: true),
            boardNames: [], boardIDs: []
        )
        let tote = SavedTag(
            id: "t2",
            product: ProductCard(id: "p2", title: "Canvas tote", store: "Bag Co", price: nil, image: nil, available: true),
            boardNames: [], boardIDs: []
        )
        backend.tagPages = [SavedTagsPage(tags: [linen, tote, tag("t3", boards: [("b1", "Summer linen")])], nextCursor: nil)]
        let model = AddTagsModel(boardID: "b1", backend: backend)
        await model.tags.load()

        #expect(model.candidates.map(\.id) == ["t1", "t2"])
        model.query = "bag"
        #expect(model.candidates.map(\.id) == ["t2"])
    }

    @Test func keepsThePickOrder() {
        let model = AddTagsModel(boardID: "b1", backend: FakeBackend())
        #expect(model.addTitle == "Select Tags to add")

        model.toggle("t2")
        model.toggle("t1")
        model.toggle("t3")
        model.toggle("t1")

        #expect(model.selection == ["t2", "t3"])
        #expect(model.addTitle == "Add 2")
    }
}

@MainActor
@Suite struct SavedTagsModelTests {
    @Test func loadsMorePagesWithoutRepeats() async {
        let backend = FakeBackend()
        backend.tagPages = [
            SavedTagsPage(tags: [tag("a"), tag("b")], nextCursor: "b"),
            SavedTagsPage(tags: [tag("b"), tag("c")], nextCursor: nil),
        ]
        let model = SavedTagsModel(backend: backend)

        await model.load()
        #expect(model.hasMore)
        await model.loadMore()

        #expect(model.tags.map(\.id) == ["a", "b", "c"])
        #expect(!model.hasMore)
    }
}
