import Foundation
import Testing

@testable import Tag

private struct CallFailed: Error {}

/// Behaves like the API: one Tag per product, `PUT` on a missing Tag is a 404, a second `POST` keeps the Tag's boards
/// and adds the picked ones. Calls can be held open with ``hold(_:)`` or made to fail once with ``failOnce``.
///
/// It also serves Profile's board calls from the same Tags, so the save sheet and Profile share one server.
@MainActor
private final class FakeTaggingBackend: TaggingBackend, BoardsBackend {
    var boardList = [summer, desk]
    var saved: [String: SavedTag] = [:]
    /// Calls that fail once, by name: `boards`, `savedTag`, `tag`, `setBoards`, `remove` or `createBoard`.
    var failOnce: Set<String> = []
    /// The board that has no room for another Tag, if any.
    var fullBoardID: String?
    private(set) var calls: [String] = []
    /// The calls other than reloading the boards list, which follows every confirmed save or removal.
    var taggingCalls: [String] { calls.filter { $0 != "boards" } }
    private var held: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var nextID = 0

    func hold(_ name: String) {
        held.insert(name)
    }

    func release(_ name: String) {
        held.remove(name)
        waiting.removeValue(forKey: name)?.resume()
    }

    func isWaiting(_ name: String) -> Bool {
        waiting[name] != nil
    }

    func boards(sort: BoardSort) async throws -> [BoardSummary] {
        calls.append("boards")
        try await step("boards")
        return boardList.map { board in
            var counted = board
            counted.tagCount = saved.values.filter { $0.boardIDs.contains(board.id) }.count
            return counted
        }
    }

    func rename(_ boardID: String, to name: String) async throws -> BoardSummary {
        calls.append("rename \(boardID) \(name)")
        guard let index = boardList.firstIndex(where: { $0.id == boardID }) else { throw BoardsError.notFound }
        boardList[index].name = name
        return boardList[index]
    }

    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary {
        calls.append("visibility \(boardID) \(visibility.rawValue)")
        guard let index = boardList.firstIndex(where: { $0.id == boardID }) else { throw BoardsError.notFound }
        boardList[index].visibility = visibility
        return boardList[index]
    }

    func deleteBoard(_ boardID: String) async throws {
        calls.append("deleteBoard \(boardID)")
        try await step("deleteBoard")
        boardList.removeAll { $0.id == boardID }
        for (productID, tag) in saved {
            saved[productID] = makeTag(id: tag.id, productID: productID, boardIDs: tag.boardIDs.filter { $0 != boardID })
        }
    }

    func moveBoard(_ boardID: String, after afterID: String?) async throws {}

    func board(_ boardID: String) async throws -> BoardContents {
        guard let board = try await boards(sort: .recent).first(where: { $0.id == boardID }) else { throw BoardsError.notFound }
        let onBoard = saved.values.filter { $0.boardIDs.contains(boardID) }.sorted { $0.id < $1.id }
        return BoardContents(board: board, items: onBoard.map { BoardItem(id: $0.id, product: $0.product) })
    }

    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int {
        calls.append("addTags \(tagIDs) \(boardID)")
        try await step("addTags")
        for (productID, tag) in saved where tagIDs.contains(tag.id) && !tag.boardIDs.contains(boardID) {
            saved[productID] = makeTag(id: tag.id, productID: productID, boardIDs: tag.boardIDs + [boardID])
        }
        return tagIDs.count
    }

    func removeTag(_ tagID: String, from boardID: String) async throws {
        calls.append("removeFromBoard \(tagID) \(boardID)")
        try await step("removeFromBoard")
        guard let (productID, tag) = saved.first(where: { $0.value.id == tagID }) else { throw BoardsError.notFound }
        saved[productID] = makeTag(id: tagID, productID: productID, boardIDs: tag.boardIDs.filter { $0 != boardID })
    }

    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws {}

    func tags(after cursor: String?) async throws -> SavedTagsPage {
        SavedTagsPage(tags: saved.values.sorted { $0.id < $1.id }, nextCursor: nil)
    }
    func search(_ query: String) async throws -> ProfileSearchResults { ProfileSearchResults(tags: [], boards: []) }

    func savedTag(productID: String) async throws -> SavedTag? {
        calls.append("savedTag \(productID)")
        try await step("savedTag")
        return saved[productID]
    }

    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag {
        calls.append("tag \(productID) \(boardIDs) \(source.rawValue)")
        try await step("tag")
        try checkRoom(on: boardIDs)
        if let existing = saved[productID] {
            let tag = makeTag(id: existing.id, productID: productID, boardIDs: APITaggingBackend.merge(existing: existing.boardIDs, picked: boardIDs))
            saved[productID] = tag
            return tag
        }
        nextID += 1
        let tag = makeTag(id: "t\(nextID)", productID: productID, boardIDs: boardIDs)
        saved[productID] = tag
        return tag
    }

    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag {
        calls.append("setBoards \(tagID) \(boardIDs)")
        try await step("setBoards")
        try checkRoom(on: boardIDs)
        guard let existing = saved.values.first(where: { $0.id == tagID }) else { throw TaggingError.tagNotFound }
        let tag = makeTag(id: tagID, productID: existing.productID, boardIDs: boardIDs)
        saved[existing.productID] = tag
        return tag
    }

    func removeTag(tagID: String) async throws {
        calls.append("remove \(tagID)")
        try await step("remove")
        if let productID = saved.first(where: { $0.value.id == tagID })?.key { saved[productID] = nil }
    }

    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary {
        calls.append("createBoard \(name) \(visibility.rawValue)")
        try await step("createBoard")
        let board = BoardSummary(id: "new-\(name)", name: name, visibility: visibility, tagCount: 0, cover: [])
        boardList.insert(board, at: 0)
        return board
    }

    private func checkRoom(on boardIDs: [String]) throws {
        if let fullBoardID, boardIDs.contains(fullBoardID) { throw TaggingError.boardFull(boardID: fullBoardID) }
    }

    private func step(_ name: String) async throws {
        if held.contains(name) {
            await withCheckedContinuation { waiting[name] = $0 }
        }
        if failOnce.remove(name) != nil { throw CallFailed() }
    }
}

private func product(_ id: String = "p1", tagged: Bool = false, available: Bool = true) -> ProductCard {
    ProductCard(id: id, title: "Linen camp shirt", store: "Field Supply", price: "$68.00", image: nil, available: available, tagged: tagged)
}

private let summer = BoardSummary(id: "b1", name: "Summer linen", visibility: .private, tagCount: 0, cover: [])
private let desk = BoardSummary(id: "b2", name: "Desk setup", visibility: .private, tagCount: 0, cover: [])

private func makeTag(id: String, productID: String, boardIDs: [String]) -> SavedTag {
    SavedTag(id: id, product: product(productID), boardNames: boardIDs, boardIDs: boardIDs)
}

@MainActor
@Suite struct TagStoreTests {
    private let backend = FakeTaggingBackend()
    private let defaults: UserDefaults
    private let store: TagStore

    init() {
        let suite = "TagStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        store = TagStore(
            backend: backend,
            boards: BoardsModel(backend: backend, defaults: defaults),
            sharePrompt: SharePrompt(accountID: nil, defaults: defaults)
        )
    }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() {
            await Task.yield()
        }
    }

    private func settleToast() async {
        await settle { store.toast != nil }
    }

    private func dismissAll() {
        while let toast = store.toast { store.dismissToast(toast) }
    }

    private func tag(_ card: ProductCard = product(), to boards: [BoardSummary]) async {
        store.tapTagButton(card, source: .explore)
        store.save(to: boards)
        await settleToast()
        dismissAll()
    }

    @Test func aConfirmedSaveIsReportedAndAFailedOneIsNot() async {
        var saved: [String] = []
        store.onSaved = { saved.append($0) }
        backend.failOnce = ["tag"]
        await tag(to: [])
        #expect(saved.isEmpty)
        await tag(to: [])
        #expect(saved == ["p1"])
    }

    // MARK: - Deleting a board

    @Test func aDeletedBoardIsNeverOfferedAgainAndItsTagsStay() async {
        await store.loadBoards()
        await tag(to: [summer, desk])
        backend.hold("boards")
        let stale = Task { await store.loadBoards() }
        await settle { backend.isWaiting("boards") }

        #expect(await store.boards.delete(summer))
        #expect(store.boardsPhase == .loaded(store.boards.boards))
        #expect(store.boards.boards.map(\.id) == [desk.id])
        backend.boardList = [summer, desk]
        backend.release("boards")
        await stale.value

        #expect(store.boards.boards.map(\.id) == [desk.id])
        #expect(store.isTagged(product()))
        #expect(backend.saved["p1"]?.boardIDs == [desk.id])
    }

    @Test func aRetriedSaveLeavesOutABoardDeletedSince() async {
        await store.loadBoards()
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer, desk])
        await settleToast()
        let failure = store.toast
        #expect(await store.boards.delete(summer))

        failure?.retry?()
        failure.map(store.dismissToast)
        await settleToast()

        #expect(backend.saved["p1"]?.boardIDs == [desk.id])
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    @Test func aRetriedSaveToANewBoardNamesOnlyTheBoardsLeft() async {
        await store.loadBoards()
        backend.failOnce = ["createBoard"]
        store.tapTagButton(product(), source: .explore)
        store.saveToNewBoard(named: "Spring trip", visibility: .private, with: [summer])
        await settleToast()
        let failure = store.toast
        #expect(await store.boards.delete(summer))

        failure?.retry?()
        failure.map(store.dismissToast)
        await settleToast()

        #expect(backend.saved["p1"]?.boardIDs == ["new-Spring trip"])
        #expect(store.toast?.message == "Tagged to Spring trip (new, private)")
    }

    @Test func aRetriedSaveLeavesOutItsNewBoardDeletedSince() async {
        await store.loadBoards()
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)
        store.saveToNewBoard(named: "Spring trip", visibility: .private, with: [desk])
        await settleToast()
        let failure = store.toast
        let created = store.boards.boards.first { $0.name == "Spring trip" }
        #expect(await store.boards.delete(created!))

        failure?.retry?()
        failure.map(store.dismissToast)
        await settleToast()

        #expect(backend.saved["p1"]?.boardIDs == [desk.id])
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    // MARK: - Tag button

    @Test func tappingAnUntaggedButtonTagsAtOnceAndOpensTheSheet() {
        store.tapTagButton(product(), source: .explore)

        #expect(store.isTagged(product()))
        #expect(store.sheet == .init(product: product(), source: .explore, mode: .new))
        #expect(backend.calls.isEmpty)
    }

    @Test func tappingOutsideUndoesTheTag() {
        store.tapTagButton(product(), source: .explore)

        store.cancelSheet()

        #expect(!store.isTagged(product()))
        #expect(store.sheet == nil)
        #expect(backend.calls.isEmpty)
    }

    @Test func tappingATaggedButtonReopensTheSheetToEdit() {
        store.tapTagButton(product(tagged: true), source: .detail)

        #expect(store.sheet?.mode == .edit)
        #expect(store.isTagged(product(tagged: true)))
    }

    @Test func cancellingAnEditKeepsTheTag() {
        store.tapTagButton(product(tagged: true), source: .explore)

        store.cancelSheet()

        #expect(store.isTagged(product(tagged: true)))
    }

    @Test func anUnavailableProductCantBeTagged() {
        store.tapTagButton(product(available: false), source: .explore)

        #expect(!store.isTagged(product(available: false)))
        #expect(store.sheet == nil)
    }

    @Test func theSameProductShowsTaggedOnEveryCard() {
        store.tapTagButton(product("p1"), source: .explore)

        #expect(store.isTagged(ProductCard(id: "p1", title: "Other copy", store: "S", price: nil, image: nil, available: true)))
        #expect(!store.isTagged(product("p2")))
    }

    // MARK: - Save sheet

    @Test func savesToPickedBoards() async {
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer])

        #expect(store.sheet == nil)
        #expect(store.isTagged(product()))
        await settleToast()
        #expect(backend.taggingCalls == ["tag p1 [\"b1\"] explore"])
        #expect(store.toast?.message == "Tagged to Summer linen")
        #expect(store.toast?.kind == .success)
        #expect(store.savedTagID(for: "p1") == "t1")
        #expect(store.boardIDs(for: "p1") == ["b1"])
    }

    @Test func savesToSeveralBoards() async {
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer, desk])

        await settleToast()
        #expect(store.toast?.message == "Tagged to 2 boards")
    }

    @Test(arguments: [TagSource.explore, .search, .feed, .friendBoard, .detail])
    func aNewTagStartsWithNoBoardsCheckedAfterASaveToSeveral(source: TagSource) async throws {
        store.tapTagButton(product("p1"), source: .explore)
        store.save(to: [summer, desk])
        await settleToast()

        store.tapTagButton(product("p2"), source: source)

        let sheet = try #require(store.sheet)
        #expect(sheet.mode == .new)
        #expect(store.initiallyCheckedBoardIDs(for: sheet.product.id, mode: sheet.mode) == [])
    }

    @Test func editingASavedTagStartsWithItsBoardsChecked() async throws {
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer, desk])
        await settleToast()

        store.tapTagButton(product(), source: .explore)

        let sheet = try #require(store.sheet)
        #expect(sheet.mode == .edit)
        #expect(store.initiallyCheckedBoardIDs(for: sheet.product.id, mode: sheet.mode) == ["b1", "b2"])
    }

    @Test func skipSavesToTagsOnly() async {
        store.tapTagButton(product(), source: .explore)

        store.save(to: [])

        await settleToast()
        #expect(backend.taggingCalls == ["tag p1 [] explore"])
        #expect(store.toast?.message == "Saved to your Tags · private")
    }

    @Test func newBoardIsCreatedAndChecked() async {
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", visibility: .private, with: [])

        await settleToast()
        #expect(backend.taggingCalls == ["createBoard Spring trip private", "tag p1 [\"new-Spring trip\"] explore"])
        #expect(store.toast?.message == "Tagged to Spring trip (new, private)")
    }

    @Test func aNewBoardFriendsCanSeeIsCreatedInOneCallAndTheToastSaysSo() async {
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", visibility: .friends, with: [])

        await settleToast()
        #expect(backend.taggingCalls == ["createBoard Spring trip friends", "tag p1 [\"new-Spring trip\"] explore"])
        #expect(store.toast?.message == "Tagged to Spring trip (new, friends can see)")
    }

    @Test func retryingAFailedNewBoardKeepsWhoCanSeeIt() async throws {
        backend.failOnce = ["createBoard"]
        store.tapTagButton(product(), source: .explore)
        store.saveToNewBoard(named: "Spring trip", visibility: .friends, with: [])
        await settleToast()
        let toast = try #require(store.toast)
        store.dismissToast(toast)

        toast.retry?()

        await settleToast()
        #expect(backend.calls.filter { $0.hasPrefix("createBoard") } == Array(repeating: "createBoard Spring trip friends", count: 2))
    }

    @Test func aFailedSaveRollsBackWithRetry() async throws {
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer])

        #expect(store.isTagged(product()))
        await settleToast()
        #expect(!store.isTagged(product()))
        #expect(store.toast?.message == "Couldn't save — try again")
        #expect(store.toast?.kind == .failure)

        let toast = try #require(store.toast)
        store.dismissToast(toast)
        toast.retry?()

        #expect(store.isTagged(product()))
        await settleToast()
        #expect(store.isTagged(product()))
        #expect(store.toast?.message == "Tagged to Summer linen")
    }

    @Test func retryingANewBoardDoesntCreateItTwice() async throws {
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", visibility: .private, with: [summer])

        await settleToast()
        #expect(!store.isTagged(product()))
        let toast = try #require(store.toast)
        #expect(toast.kind == .failure)
        store.dismissToast(toast)
        toast.retry?()
        await settleToast()
        #expect(store.isTagged(product()))
        #expect(backend.calls.filter { $0 == "createBoard Spring trip private" }.count == 1)
        #expect(backend.taggingCalls.last == "tag p1 [\"b1\", \"new-Spring trip\"] explore")
    }

    @Test func editingATagReplacesItsBoards() async {
        await tag(to: [summer])

        store.tapTagButton(product(), source: .explore)
        #expect(store.sheet?.mode == .edit)
        store.save(to: [desk])

        await settleToast()
        #expect(backend.taggingCalls.last == "setBoards t1 [\"b2\"]")
        #expect(store.boardIDs(for: "p1") == ["b2"])
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    @Test func savingAnEditWithNoBoardsCheckedTakesTheTagOffAllOfThem() async {
        await tag(to: [summer, desk])

        store.tapTagButton(product(), source: .explore)
        store.save(to: [])

        await settleToast()
        #expect(backend.taggingCalls.last == "setBoards t1 []")
        #expect(store.boardIDs(for: "p1") == [])
        #expect(store.isTagged(product()))
        #expect(store.toast?.message == "Saved to your Tags · private")
    }

    @Test func onlyANewTagNeedsABoardForSave() {
        #expect(!TagStore.SheetRequest.Mode.new.canSave(to: []))
        #expect(TagStore.SheetRequest.Mode.new.canSave(to: [summer]))
        #expect(TagStore.SheetRequest.Mode.edit.canSave(to: []))
        #expect(TagStore.SheetRequest.Mode.edit.canSave(to: [summer]))
    }

    @Test func onlyANewTagCanSkip() {
        #expect(TagStore.SheetRequest.Mode.new.canSkip)
        #expect(!TagStore.SheetRequest.Mode.edit.canSkip)
    }

    @Test func savingANewTagToAFullBoardSaysSoWithoutRetry() async {
        await store.loadBoards()
        backend.fullBoardID = summer.id
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer, desk])

        await settleToast()
        #expect(store.toast?.message == "Not saved. Summer linen is full (200 Tags).")
        #expect(store.toast?.kind == .failure)
        #expect(store.toast?.retry == nil)
        #expect(!store.isTagged(product()))
    }

    @Test func addingATagToAFullBoardKeepsItsBoardsAndSaysSo() async {
        await store.loadBoards()
        await tag(to: [desk])
        backend.fullBoardID = summer.id
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer, desk])

        await settleToast()
        #expect(store.toast?.message == "Not saved. Summer linen is full (200 Tags).")
        #expect(store.toast?.retry == nil)
        #expect(store.boardIDs(for: "p1") == ["b2"])
    }

    @Test func theFullBoardMessageShortensLongNamesAndCopesWithoutOne() {
        #expect(TagStore.boardFullMessage(board: "A very long board name indeed") == "Not saved. A very long board n… is full (200 Tags).")
        #expect(TagStore.boardFullMessage(board: nil) == "Not saved. That board is full (200 Tags).")
    }

    @Test func onlyAFullBoardAnswerCountsAsFull() {
        #expect(APITaggingBackend.error(for: .init(boardId: "b1", error: .boardFull)) == .boardFull(boardID: "b1"))
        #expect(APITaggingBackend.error(for: .init(error: .unknownBoard)) == .unexpectedResponse)
    }

    @Test func aListOfBoardsWithMoreToShowEndsPartwayThroughARow() {
        #expect(BoardListHeight.preferred(content: 232) == 232)
        #expect(BoardListHeight.preferred(content: 592) == 266)
        #expect(BoardListHeight.visible(content: 232, available: 300) == 300)
        #expect(BoardListHeight.visible(content: 232, available: 231.999) == 231.999)
        #expect(BoardListHeight.visible(content: 232, available: 180) == 146)
        #expect(BoardListHeight.visible(content: 592, available: 265.999) == 266)
    }

    @Test func removesATag() async {
        await tag(to: [summer])

        store.tapTagButton(product(), source: .explore)
        store.removeTag()

        #expect(!store.isTagged(product()))
        await settleToast()
        #expect(backend.taggingCalls.last == "remove t1")
        #expect(!store.isTagged(product()))
        #expect(store.savedTagID(for: "p1") == nil)
        #expect(store.toast?.message == "Removed from your Tags")
    }

    @Test func removesATagLoadedAsTaggedByFindingItsID() async {
        backend.saved["p1"] = makeTag(id: "t9", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settleToast()
        #expect(backend.taggingCalls == ["savedTag p1", "remove t9"])
        #expect(!store.isTagged(product(tagged: true)))
    }

    @Test func aFailedRemoveRollsBack() async {
        backend.failOnce = ["remove"]
        backend.saved["p1"] = makeTag(id: "t9", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settleToast()
        #expect(store.isTagged(product(tagged: true)))
        #expect(store.toast?.kind == .failure)
    }

    // MARK: - Confirmed state and ordering

    @Test func loadingAnEditedTagKeepsItTaggedAndLearnsItsBoards() async throws {
        backend.saved["p1"] = makeTag(id: "t9", productID: "p1", boardIDs: ["b2"])
        store.tapTagButton(product(tagged: true), source: .explore)

        try await store.loadSavedTag(productID: "p1")

        #expect(store.isTagged(product(tagged: true)))
        #expect(store.isTagged(product(tagged: false)))
        #expect(store.boardIDs(for: "p1") == ["b2"])
    }

    @Test func aFailedTagLoadIsReported() async {
        backend.failOnce = ["savedTag"]

        await #expect(throws: CallFailed.self) { try await store.loadSavedTag(productID: "p1") }

        #expect(store.boardIDs(for: "p1") == nil)
    }

    @Test func aRemovedTagCanBeTaggedAgain() async {
        await tag(to: [summer])
        store.tapTagButton(product(), source: .explore)
        store.removeTag()
        await settleToast()
        dismissAll()

        await tag(to: [desk])

        #expect(backend.taggingCalls.last == "tag p1 [\"b2\"] explore")
        #expect(store.isTagged(product()))
        #expect(store.savedTagID(for: "p1") == "t2")
    }

    @Test func aStaleTagIDFallsBackToANewTag() async {
        await tag(to: [summer])
        backend.saved["p1"] = nil

        store.tapTagButton(product(), source: .explore)
        store.save(to: [desk])
        await settleToast()

        #expect(Array(backend.taggingCalls.suffix(2)) == ["setBoards t1 [\"b2\"]", "tag p1 [\"b2\"] explore"])
        #expect(store.toast?.kind == .success)
        #expect(store.savedTagID(for: "p1") == "t2")
    }

    @Test func removeDuringASaveWaitsForItAndRemovesTheTag() async {
        backend.hold("tag")
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle { backend.isWaiting("tag") }

        store.tapTagButton(product(), source: .explore)
        #expect(store.sheet?.mode == .edit)
        store.removeTag()
        #expect(!store.isTagged(product()))
        #expect(backend.taggingCalls == ["tag p1 [\"b1\"] explore"])

        backend.release("tag")
        await settle { store.toasts.count == 2 }

        #expect(backend.taggingCalls == ["tag p1 [\"b1\"] explore", "remove t1"])
        #expect(backend.saved["p1"] == nil)
        #expect(!store.isTagged(product()))
        #expect(store.toasts.map(\.message) == ["Tagged to Summer linen", "Removed from your Tags"])
    }

    @Test func aFailedEditRollsBackToTheConfirmedBoards() async {
        await tag(to: [summer])
        backend.failOnce = ["setBoards"]

        store.tapTagButton(product(), source: .explore)
        store.save(to: [desk])
        #expect(store.boardIDs(for: "p1") == ["b2"])
        await settleToast()

        #expect(store.toast?.kind == .failure)
        #expect(store.isTagged(product()))
        #expect(store.boardIDs(for: "p1") == ["b1"])
    }

    @Test func aFailureDropsTheCallsQueuedBehindIt() async {
        backend.hold("tag")
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle { backend.isWaiting("tag") }
        store.tapTagButton(product(), source: .explore)
        store.save(to: [desk])

        backend.release("tag")
        await settleToast()
        for _ in 0..<50 { await Task.yield() }

        #expect(backend.taggingCalls == ["tag p1 [\"b1\"] explore"])
        #expect(!store.isTagged(product()))
        #expect(store.toasts.map(\.kind) == [.failure])
    }

    // MARK: - Toasts

    @Test func failuresWaitAheadOfSuccesses() async {
        await tag(product("p1"), to: [summer])
        store.tapTagButton(product("p1"), source: .explore)
        store.save(to: [desk])
        await settleToast()
        #expect(store.toast?.kind == .success)

        backend.failOnce = ["tag"]
        store.tapTagButton(product("p2"), source: .explore)
        store.save(to: [summer])
        await settle { store.toasts.count == 2 }

        #expect(store.toasts.map(\.kind) == [.failure, .success])
        store.dismissToast(store.toast!)
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    @Test func keepsAtMostAFewToastsDroppingOldSuccessesFirst() async {
        for index in 1...6 {
            store.tapTagButton(product("p\(index)"), source: .explore)
            store.save(to: [])
        }
        await settle { store.toasts.count == TagStore.toastLimit }
        for _ in 0..<100 { await Task.yield() }

        #expect(store.toasts.count == TagStore.toastLimit)
    }

    // MARK: - Boards and copy

    @Test func loadsBoards() async {
        await store.loadBoards()

        #expect(store.boardsPhase == .loaded([summer, desk]))
    }

    @Test func formatsSavedMessages() {
        #expect(TagStore.savedMessage(boards: [], newBoard: nil) == "Saved to your Tags · private")
        #expect(TagStore.savedMessage(boards: ["Summer linen"], newBoard: nil) == "Tagged to Summer linen")
        #expect(TagStore.savedMessage(boards: ["Spring trip"], newBoard: .private) == "Tagged to Spring trip (new, private)")
        #expect(TagStore.savedMessage(boards: ["Summer linen", "Spring trip"], newBoard: .private) == "Tagged to 2 boards")
    }

    @Test func anAlreadyTaggedProductKeepsItsBoards() {
        #expect(APITaggingBackend.merge(existing: ["b1"], picked: []) == ["b1"])
        #expect(APITaggingBackend.merge(existing: ["b1"], picked: ["b2", "b1"]) == ["b1", "b2"])
        #expect(APITaggingBackend.merge(existing: [], picked: ["b2"]) == ["b2"])
    }

    // MARK: - Profile and the save sheet stay in step

    private func board(_ summary: BoardSummary) -> BoardModel {
        BoardModel(
            board: summary,
            boards: store.boards,
            backend: backend,
            sharePrompt: SharePrompt(accountID: nil, defaults: defaults),
            retryDelay: .zero,
            changes: TagBoardChanges(
                willChange: store.boardsWillChange(forProducts:),
                didChange: store.boardsDidChange(forProducts:)
            )
        )
    }

    @Test func aTagTakenOffABoardOnProfileIsNeverPutBackByTheSaveSheet() async throws {
        await tag(to: [summer])
        await settle { store.boardIDs(for: "p1") == ["b1"] }
        let summerBoard = board(summer)
        await summerBoard.load()

        await summerBoard.remove(try #require(backend.saved["p1"]).id)

        #expect(store.boardIDs(for: "p1") == nil)
        store.tapTagButton(product(tagged: true), source: .explore)
        try await store.loadSavedTag(productID: "p1")
        #expect(store.boardIDs(for: "p1") == [])
        store.save(to: [])
        await settle { backend.calls.contains { $0.hasPrefix("setBoards") } }
        await settle { store.boardIDs(for: "p1") == [] }
        #expect(backend.saved["p1"]?.boardIDs == [])
    }

    @Test func aTagAddedToABoardOnProfileShowsCheckedInTheSaveSheet() async throws {
        await tag(to: [summer])
        await settle { store.boardIDs(for: "p1") == ["b1"] }
        let deskBoard = board(desk)
        await deskBoard.load()

        await deskBoard.add([try #require(backend.saved["p1"])])

        #expect(store.boardIDs(for: "p1") == nil)
        try await store.loadSavedTag(productID: "p1")
        #expect(store.boardIDs(for: "p1") == ["b1", "b2"])
    }

    @Test func aProfileChangeWhileASaveIsOutDropsTheSavesBoardList() async {
        backend.hold("tag")
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle { backend.isWaiting("tag") }

        store.boardsWillChange(forProducts: ["p1"])
        store.boardsDidChange(forProducts: ["p1"])
        backend.release("tag")
        await settle { store.revision == 1 && store.boardIDs(for: "p1") == nil }

        #expect(store.boardIDs(for: "p1") == nil)
        #expect(store.savedTagID(for: "p1") != nil)
    }

    @Test func savesAndRemovalsFromTheSheetRefreshProfile() async {
        let summerBoard = board(summer)
        await summerBoard.load()
        #expect(summerBoard.items.isEmpty)

        await tag(to: [summer])
        await settle { store.boards.boards.first { $0.id == "b1" }?.tagCount == 1 }
        #expect(store.revision == 1)
        await summerBoard.load()
        #expect(summerBoard.items.map(\.product.id) == ["p1"])

        store.tapTagButton(product(tagged: true), source: .explore)
        store.removeTag()
        await settle { store.revision == 2 && store.boards.boards.first { $0.id == "b1" }?.tagCount == 0 }
        await summerBoard.load()
        #expect(summerBoard.items.isEmpty)
    }

    @Test func theFirstTagSavedFromTheSheetOffersToShareItsBoardOnce() async {
        let store = TagStore(
            backend: backend,
            boards: BoardsModel(backend: backend, defaults: defaults),
            sharePrompt: SharePrompt(accountID: "u1", defaults: defaults)
        )
        await store.loadBoards()

        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle { store.shareOffer != nil }
        #expect(store.shareOffer?.id == "b1")
        await store.shareOfferedBoard()
        #expect(backend.calls.contains("visibility b1 friends"))
        #expect(store.boards.boards.first { $0.id == "b1" }?.visibility == .friends)

        store.tapTagButton(product("p2"), source: .explore)
        store.save(to: [desk])
        await settle { store.revision == 2 }
        for _ in 0..<50 { await Task.yield() }
        #expect(store.shareOffer == nil)
    }

    // MARK: - Second review

    @Test func whileARemovalOnProfileIsOutTheSheetCantSeeOrSaveTheTagsBoards() async throws {
        await tag(to: [summer])
        await settle { store.boardIDs(for: "p1") == ["b1"] }
        let summerBoard = board(summer)
        await summerBoard.load()
        backend.hold("removeFromBoard")

        let removing = Task { await summerBoard.remove(try #require(backend.saved["p1"]).id) }
        await settle { backend.isWaiting("removeFromBoard") }

        #expect(store.isBoardsChangePending(for: "p1"))
        #expect(store.boardIDs(for: "p1") == nil)
        try await store.loadSavedTag(productID: "p1")
        #expect(store.boardIDs(for: "p1") == nil)
        let versionDuring = store.boardsVersion(for: "p1")
        backend.release("removeFromBoard")
        try await removing.value

        #expect(!store.isBoardsChangePending(for: "p1"))
        #expect(store.boardsVersion(for: "p1") > versionDuring)
        try await store.loadSavedTag(productID: "p1")
        #expect(store.boardIDs(for: "p1") == [])
    }

    @Test func whileAnAddOnProfileIsOutTheSheetCantSeeTheTagsBoards() async throws {
        await tag(to: [summer])
        await settle { store.boardIDs(for: "p1") == ["b1"] }
        let deskBoard = board(desk)
        await deskBoard.load()
        backend.hold("addTags")

        let adding = Task { await deskBoard.add([try #require(backend.saved["p1"])]) }
        await settle { backend.isWaiting("addTags") }
        #expect(store.boardIDs(for: "p1") == nil)
        #expect(store.isBoardsChangePending(for: "p1"))
        backend.release("addTags")
        try await adding.value

        try await store.loadSavedTag(productID: "p1")
        #expect(store.boardIDs(for: "p1") == ["b1", "b2"])
    }

    @Test func aChangeIsRecordedForAProductTheStoreHasNeverSeen() {
        store.boardsWillChange(forProducts: ["p9"])

        #expect(store.boardsVersion(for: "p9") == 1)
        #expect(store.isBoardsChangePending(for: "p9"))
        store.boardsDidChange(forProducts: ["p9"])
        #expect(!store.isBoardsChangePending(for: "p9"))
    }

    @Test func aTagSavedToANewBoardKeepsItWhileTheSaveIsOut() async {
        backend.hold("tag")
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", visibility: .private, with: [summer])
        await settle { backend.isWaiting("tag") }

        #expect(store.boardIDs(for: "p1") == nil)
        backend.release("tag")
        await settle { store.boardIDs(for: "p1") != nil }
        #expect(store.boardIDs(for: "p1") == ["b1", "new-Spring trip"])
        #expect(store.boards.boards.contains { $0.id == "new-Spring trip" })
    }

    @Test func anEditSheetForATagThatNoLongerExistsBecomesANewTag() async throws {
        store.tapTagButton(product(tagged: true), source: .explore)
        #expect(store.sheet?.mode == .edit)

        try await store.loadSavedTag(productID: "p1")

        #expect(store.sheet?.mode == .new)
        #expect(store.isTagged(product(tagged: true)))
    }

    @Test func noShareOfferWhenAPickedBoardAlreadyHadTags() async {
        let store = TagStore(
            backend: backend,
            boards: BoardsModel(backend: backend, defaults: defaults),
            sharePrompt: SharePrompt(accountID: "u2", defaults: defaults)
        )
        backend.saved["p0"] = makeTag(id: "t0", productID: "p0", boardIDs: ["b1"])
        await store.loadBoards()

        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer, desk])
        await settle { store.revision == 1 }
        for _ in 0..<50 { await Task.yield() }

        #expect(store.shareOffer == nil)
    }
}
