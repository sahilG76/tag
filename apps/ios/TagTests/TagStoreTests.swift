import Foundation
import Testing

@testable import Tag

private struct CallFailed: Error {}

/// Behaves like the API: one Tag per product, `PUT` on a missing Tag is a 404, a second `POST` keeps the Tag's boards
/// and adds the picked ones. Calls can be held open with ``hold(_:)`` or made to fail once with ``failOnce``.
@MainActor
private final class FakeTaggingBackend: TaggingBackend {
    var boardList = [BoardChoice(id: "b1", name: "Summer linen", cover: nil), BoardChoice(id: "b2", name: "Desk setup", cover: nil)]
    var saved: [String: SavedTag] = [:]
    /// Calls that fail once, by name: `boards`, `savedTag`, `tag`, `setBoards`, `remove` or `createBoard`.
    var failOnce: Set<String> = []
    private(set) var calls: [String] = []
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

    func boards() async throws -> [BoardChoice] {
        calls.append("boards")
        try await step("boards")
        return boardList
    }

    func savedTag(productID: String) async throws -> SavedTag? {
        calls.append("savedTag \(productID)")
        try await step("savedTag")
        return saved[productID]
    }

    func tag(productID: String, boardIDs: [String], source: TagSource) async throws -> SavedTag {
        calls.append("tag \(productID) \(boardIDs) \(source.rawValue)")
        try await step("tag")
        if let existing = saved[productID] {
            let tag = SavedTag(id: existing.id, productID: productID, boardIDs: APITaggingBackend.merge(existing: existing.boardIDs, picked: boardIDs))
            saved[productID] = tag
            return tag
        }
        nextID += 1
        let tag = SavedTag(id: "t\(nextID)", productID: productID, boardIDs: boardIDs)
        saved[productID] = tag
        return tag
    }

    func setBoards(tagID: String, boardIDs: [String]) async throws -> SavedTag {
        calls.append("setBoards \(tagID) \(boardIDs)")
        try await step("setBoards")
        guard let existing = saved.values.first(where: { $0.id == tagID }) else { throw TaggingError.tagNotFound }
        let tag = SavedTag(id: tagID, productID: existing.productID, boardIDs: boardIDs)
        saved[existing.productID] = tag
        return tag
    }

    func removeTag(tagID: String) async throws {
        calls.append("remove \(tagID)")
        try await step("remove")
        if let productID = saved.first(where: { $0.value.id == tagID })?.key { saved[productID] = nil }
    }

    func createBoard(name: String) async throws -> BoardChoice {
        calls.append("createBoard \(name)")
        try await step("createBoard")
        let board = BoardChoice(id: "new-\(name)", name: name, cover: nil)
        boardList.insert(board, at: 0)
        return board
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

    private func tag(_ card: ProductCard = product(), to boards: [BoardChoice]) async {
        store.tapTagButton(card, source: .explore)
        store.save(to: boards)
        await settleToast()
        dismissAll()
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
        #expect(backend.calls == ["tag p1 [\"b1\"] explore"])
        #expect(store.toast?.message == "Tagged to Summer linen")
        #expect(store.toast?.kind == .success)
        #expect(store.savedTagID(for: "p1") == "t1")
        #expect(store.boardIDs(for: "p1") == ["b1"])
        #expect(store.lastUsedBoardIDs == ["b1"])
    }

    @Test func savesToSeveralBoards() async {
        store.tapTagButton(product(), source: .explore)

        store.save(to: [summer, desk])

        await settleToast()
        #expect(store.toast?.message == "Tagged to 2 boards")
    }

    @Test func skipSavesToTagsOnly() async {
        defaults.set(["b2"], forKey: "tagging.lastBoardIDs")
        store.tapTagButton(product(), source: .explore)

        store.save(to: [])

        await settleToast()
        #expect(backend.calls == ["tag p1 [] explore"])
        #expect(store.toast?.message == "Saved to your Tags · private")
        #expect(store.lastUsedBoardIDs == ["b2"])
    }

    @Test func newBoardIsCreatedAndChecked() async {
        store.tapTagButton(product(), source: .explore)

        store.saveToNewBoard(named: "Spring trip", with: [])

        await settleToast()
        #expect(backend.calls == ["createBoard Spring trip", "tag p1 [\"new-Spring trip\"] explore"])
        #expect(store.toast?.message == "Tagged to Spring trip (new, private)")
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

        store.saveToNewBoard(named: "Spring trip", with: [summer])

        await settleToast()
        #expect(!store.isTagged(product()))
        let toast = try #require(store.toast)
        #expect(toast.kind == .failure)
        store.dismissToast(toast)
        toast.retry?()
        await settleToast()
        #expect(store.isTagged(product()))
        #expect(backend.calls.filter { $0 == "createBoard Spring trip" }.count == 1)
        #expect(backend.calls.last == "tag p1 [\"b1\", \"new-Spring trip\"] explore")
    }

    @Test func editingATagReplacesItsBoards() async {
        await tag(to: [summer])

        store.tapTagButton(product(), source: .explore)
        #expect(store.sheet?.mode == .edit)
        store.save(to: [desk])

        await settleToast()
        #expect(backend.calls.last == "setBoards t1 [\"b2\"]")
        #expect(store.boardIDs(for: "p1") == ["b2"])
        #expect(store.toast?.message == "Tagged to Desk setup")
    }

    @Test func removesATag() async {
        await tag(to: [summer])

        store.tapTagButton(product(), source: .explore)
        store.removeTag()

        #expect(!store.isTagged(product()))
        await settleToast()
        #expect(backend.calls.last == "remove t1")
        #expect(!store.isTagged(product()))
        #expect(store.savedTagID(for: "p1") == nil)
        #expect(store.toast?.message == "Removed from your Tags")
    }

    @Test func removesATagLoadedAsTaggedByFindingItsID() async {
        backend.saved["p1"] = SavedTag(id: "t9", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settleToast()
        #expect(backend.calls == ["savedTag p1", "remove t9"])
        #expect(!store.isTagged(product(tagged: true)))
    }

    @Test func aFailedRemoveRollsBack() async {
        backend.failOnce = ["remove"]
        backend.saved["p1"] = SavedTag(id: "t9", productID: "p1", boardIDs: ["b1"])
        store.tapTagButton(product(tagged: true), source: .explore)

        store.removeTag()

        await settleToast()
        #expect(store.isTagged(product(tagged: true)))
        #expect(store.toast?.kind == .failure)
    }

    // MARK: - Confirmed state and ordering

    @Test func loadingAnEditedTagKeepsItTaggedAndLearnsItsBoards() async throws {
        backend.saved["p1"] = SavedTag(id: "t9", productID: "p1", boardIDs: ["b2"])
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

        #expect(backend.calls.last == "tag p1 [\"b2\"] explore")
        #expect(store.isTagged(product()))
        #expect(store.savedTagID(for: "p1") == "t2")
    }

    @Test func aStaleTagIDFallsBackToANewTag() async {
        await tag(to: [summer])
        backend.saved["p1"] = nil

        store.tapTagButton(product(), source: .explore)
        store.save(to: [desk])
        await settleToast()

        #expect(Array(backend.calls.suffix(2)) == ["setBoards t1 [\"b2\"]", "tag p1 [\"b2\"] explore"])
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
        #expect(backend.calls == ["tag p1 [\"b1\"] explore"])

        backend.release("tag")
        await settle { store.toasts.count == 2 }

        #expect(backend.calls == ["tag p1 [\"b1\"] explore", "remove t1"])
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

        #expect(backend.calls == ["tag p1 [\"b1\"] explore"])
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
        #expect(TagStore.savedMessage(boards: [], newBoard: false) == "Saved to your Tags · private")
        #expect(TagStore.savedMessage(boards: ["Summer linen"], newBoard: false) == "Tagged to Summer linen")
        #expect(TagStore.savedMessage(boards: ["Spring trip"], newBoard: true) == "Tagged to Spring trip (new, private)")
        #expect(TagStore.savedMessage(boards: ["Summer linen", "Spring trip"], newBoard: true) == "Tagged to 2 boards")
    }

    @Test func anAlreadyTaggedProductKeepsItsBoards() {
        #expect(APITaggingBackend.merge(existing: ["b1"], picked: []) == ["b1"])
        #expect(APITaggingBackend.merge(existing: ["b1"], picked: ["b2", "b1"]) == ["b1", "b2"])
        #expect(APITaggingBackend.merge(existing: [], picked: ["b2"]) == ["b2"])
    }
}
