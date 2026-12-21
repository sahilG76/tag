import Foundation
import Testing

@testable import Tag

private struct CallFailed: Error {}

@MainActor
private final class FakeTaggingBackend: TaggingBackend {
    var boardList = [BoardChoice(id: "b1", name: "Summer linen", cover: nil), BoardChoice(id: "b2", name: "Desk setup", cover: nil)]
    var saved: [String: SavedTag] = [:]
    var failNext = false
    /// Calls that fail once, by name: `tag`, `setBoards`, `remove` or `createBoard`.
    var failOnce: Set<String> = []
    private(set) var calls: [String] = []

    func boards() async throws -> [BoardChoice] {
        calls.append("boards")
        return boardList
    }

    func savedTag(productID: String) async throws -> SavedTag? {
        calls.append("savedTag \(productID)")
        return saved[productID]
    }

    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag {
        calls.append("tag \(productID) \(boardIDs) \(source.rawValue)")
        try failIfAsked()
        let tag = SavedTag(id: "t-\(productID)", productID: productID, boardIDs: boardIDs)
        saved[productID] = tag
        return tag
    }

    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag {
        calls.append("setBoards \(tagID) \(boardIDs)")
        try failIfAsked()
        let productID = String(tagID.dropFirst(2))
        let tag = SavedTag(id: tagID, productID: productID, boardIDs: boardIDs)
        saved[productID] = tag
        return tag
    }

    func removeTag(tagID: String) async throws {
        calls.append("remove \(tagID)")
        try failIfAsked()
        saved[String(tagID.dropFirst(2))] = nil
    }

    func createBoard(name: String) async throws -> BoardChoice {
        calls.append("createBoard \(name)")
        try failIfAsked()
        let board = BoardChoice(id: "new-\(name)", name: name, cover: nil)
        boardList.insert(board, at: 0)
        return board
    }

    private func failIfAsked(_ name: String = #function) throws {
        let call = String(name.prefix { $0 != "(" }).replacingOccurrences(of: "removeTag", with: "remove")
        if failOnce.remove(call) != nil { throw CallFailed() }
        if failNext {
            failNext = false
            throw CallFailed()
        }
    }
}

private func product(_ id: String = "p1", tagged: Bool = false, available: Bool = true) -> ProductCard {
    ProductCard(id: id, title: "Linen camp shirt", store: "Field Supply", price: "$68.00", image: nil, available: available, tagged: tagged)
}

private let summer = BoardChoice(id: "b1", name: "Summer linen", cover: nil)
private let desk = BoardChoice(id: "b2", name: "Desk setup", cover: nil)

@MainActor
@Suite struct TagStoreTests {
    private let backend = FakeTaggingBackend()
    private let defaults: UserDefaults
    private let store: TagStore

    init() {
        let suite = "TagStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        store = TagStore(backend: backend, defaults: defaults)
    }

    private func settle() async {
        for _ in 0..<200 where store.toast == nil {
            await Task.yield()
        }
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
        #expect(store.isTagged(product()) == false)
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
        await settle()
        #expect(backend.calls == ["tag p1 [\"b1\"] explore"])
        #expect(store.toast?.message == "Tagged to Summer linen")
        #expect(store.toast?.kind == .success)
        #expect(store.savedTagID(for: "p1") == "t-p1")
        #expect(store.lastUsedBoardIDs == ["b1"])
    }

    @Test func savesToSeveralBoards() async {
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer, desk])

        await settle()
        #expect(store.toast?.message == "Tagged to 2 boards")
    }

    @Test func skipSavesToTagsOnly() async {
        defaults.set(["b2"], forKey: "tagging.lastBoardIDs")
        store.tapTagButton(product(), source: .explore)

        store.save(to: [])

        await settle()
        #expect(backend.calls == ["tag p1 [] explore"])
        #expect(store.toast?.message == "Saved to your Tags · private")
        #expect(store.lastUsedBoardIDs == ["b2"])
    }

    @Test func newBoardIsCreatedAndChecked() async {
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", with: [])

        await settle()
        #expect(backend.calls == ["createBoard Spring trip", "tag p1 [\"new-Spring trip\"] explore"])
        #expect(store.toast?.message == "Tagged to Spring trip (new, private)")
    }

    @Test func aFailedSaveRollsBackWithRetry() async throws {
        backend.failNext = true
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer])

        #expect(store.isTagged(product()))
        await settle()
        #expect(!store.isTagged(product()))
        #expect(store.toast?.message == "Couldn't save — try again")
        #expect(store.toast?.kind == .failure)

        let retry = try #require(store.toast?.retry)
        store.dismissToast(try #require(store.toast))
        retry()

        #expect(store.isTagged(product()))
        await settle()
        #expect(store.isTagged(product()))
        #expect(store.toast?.message == "Tagged to Summer linen")
    }

    @Test func retryingANewBoardDoesntCreateItTwice() async throws {
        backend.failOnce = ["tag"]
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", with: [summer])

        await settle()
        #expect(!store.isTagged(product()))
        let toast = try #require(store.toast)
        #expect(toast.kind == .failure)
        store.dismissToast(toast)
        toast.retry?()
        await settle()
        #expect(store.isTagged(product()))
        #expect(backend.calls.filter { $0 == "createBoard Spring trip" }.count == 1)
        #expect(backend.calls.last == "tag p1 [\"b1\", \"new-Spring trip\"] explore")
    }

    @Test func editingATagReplacesItsBoards() async {
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle()
        store.dismissToast(store.toast!)

        store.tapTagButton(product(), source: .explore)
        #expect(store.sheet?.mode == .edit)
        store.save(to: [desk])

        await settle()
        #expect(backend.calls.last == "setBoards t-p1 [\"b2\"]")
        #expect(store.boardIDs(for: "p1") == ["b2"])
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    @Test func removesATag() async {
        store.tapTagButton(product(), source: .explore)
        store.save(to: [summer])
        await settle()
        store.dismissToast(store.toast!)

        store.tapTagButton(product(), source: .explore)
        store.removeTag()

        #expect(!store.isTagged(product()))
        await settle()
        #expect(backend.calls.last == "remove t-p1")
        #expect(!store.isTagged(product()))
        #expect(store.toast?.message == "Removed from your Tags")
    }

    @Test func removesATagLoadedAsTaggedByFindingItsID() async {
        backend.saved["p1"] = SavedTag(id: "t-p1", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settle()
        #expect(backend.calls == ["savedTag p1", "remove t-p1"])
        #expect(!store.isTagged(product(tagged: true)))
    }

    @Test func aFailedRemoveRollsBack() async {
        backend.failNext = true
        backend.saved["p1"] = SavedTag(id: "t-p1", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settle()
        #expect(store.isTagged(product(tagged: true)))
        #expect(store.toast?.kind == .failure)
    }

    @Test func loadsTheBoardsAnEditedTagIsOn() async {
        backend.saved["p1"] = SavedTag(id: "t-p1", productID: "p1", boardIDs: ["b2"])

        await store.loadSavedTag(productID: "p1")

        #expect(store.boardIDs(for: "p1") == ["b2"])
    }

    @Test func loadsBoards() async {
        await store.loadBoards()

        #expect(store.boardsPhase == .loaded([summer, desk]))
    }

    @Test func formatsSavedMessages() {
        #expect(TagStore.savedMessage(boards: [], newBoard: false) == "Saved to your Tags · private")
        #expect(TagStore.savedMessage(boards: ["Summer linen"], newBoard: false) == "Tagged to Summer linen")
        #expect(TagStore.savedMessage(boards: ["Spring trip"], newBoard: true) == "Tagged to Spring trip (new, private)")
        #expect(TagStore.savedMessage(boards: ["Summer linen", "Spring trip"], newBoard: true) == "Tagged to 2 boards")
    }
}
