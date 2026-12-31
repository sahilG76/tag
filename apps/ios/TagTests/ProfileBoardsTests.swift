import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

private func product(_ id: String) -> ProductCard {
    ProductCard(id: "p-\(id)", title: "Product \(id)", store: "Field Supply", price: "$68.00", image: nil, available: true)
}

private func summary(_ id: String = "b1", name: String = "Summer linen", visibility: BoardVisibility = .private, count: Int = 0, cover: [String] = []) -> BoardSummary {
    BoardSummary(id: id, name: name, visibility: visibility, tagCount: count, cover: cover.map { ProductImage(key: $0, width: 1, height: 1, blurhash: nil) })
}

private func tag(_ id: String, boards: [(String, String)] = []) -> SavedTag {
    SavedTag(id: id, product: product(id), boardNames: boards.map(\.1), boardIDs: boards.map(\.0))
}

private func items(_ ids: [String]) -> [BoardItem] {
    ids.map { BoardItem(id: $0, product: product($0)) }
}

private func isolatedDefaults() -> UserDefaults {
    let name = "ProfileBoardsTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Waits, yielding, until `condition` holds.
@MainActor
private func eventually(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() {
        await Task.yield()
    }
    #expect(condition())
}

/// Holds a call open until the test releases it.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func wait() async {
        for await _ in stream { return }
    }

    func open() {
        continuation.yield()
        continuation.finish()
    }
}

/// A ``BoardsBackend`` whose every call runs a replaceable handler and is recorded.
@MainActor
private final class FakeBackend: BoardsBackend {
    private let lock = NSLock()
    private var _calls: [String] = []

    var onBoards: (BoardSort) async throws -> [BoardSummary] = { _ in [] }
    var onCreate: (String) async throws -> BoardSummary = { summary("new", name: $0) }
    var onRename: (String) async throws -> String = { $0 }
    var onSetVisibility: (BoardVisibility) async throws -> BoardVisibility = { $0 }
    var onDelete: (String) async throws -> Void = { _ in }
    var onMoveBoard: (String, String?) async throws -> Void = { _, _ in }
    var onBoard: () async throws -> BoardContents = { throw BoardsError.notFound }
    var onAddTags: ([String]) async throws -> Int = { $0.count }
    var onRemove: (String) async throws -> Void = { _ in }
    var onMoveTag: (String, String?) async throws -> Void = { _, _ in }
    var onTags: (String?) async throws -> SavedTagsPage = { _ in SavedTagsPage(tags: [], nextCursor: nil) }
    var onSearch: (String) async throws -> ProfileSearchResults = { _ in ProfileSearchResults(tags: [], boards: []) }

    var calls: [String] { lock.withLock { _calls } }

    func calls(_ prefix: String) -> [String] {
        calls.filter { $0.hasPrefix(prefix) }
    }

    private func record(_ call: String) {
        lock.withLock { _calls.append(call) }
    }

    func boards(sort: BoardSort) async throws -> [BoardSummary] {
        record("boards \(sort.rawValue)")
        return try await onBoards(sort)
    }

    func createBoard(name: String, visibility: BoardVisibility) async throws -> BoardSummary {
        record("create \(name) \(visibility.rawValue)")
        var board = try await onCreate(name)
        board.visibility = visibility
        return board
    }

    func rename(_ boardID: String, to name: String) async throws -> BoardSummary {
        record("rename \(boardID) \(name)")
        return summary(boardID, name: try await onRename(name))
    }

    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary {
        record("visibility \(boardID) \(visibility.rawValue)")
        return summary(boardID, visibility: try await onSetVisibility(visibility))
    }

    func deleteBoard(_ boardID: String) async throws {
        record("delete \(boardID)")
        try await onDelete(boardID)
    }

    func moveBoard(_ boardID: String, after afterID: String?) async throws {
        record("moveBoard \(boardID) after \(afterID ?? "-")")
        try await onMoveBoard(boardID, afterID)
    }

    func board(_ boardID: String) async throws -> BoardContents {
        record("board \(boardID)")
        return try await onBoard()
    }

    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int {
        record("add \(tagIDs.joined(separator: ","))")
        return try await onAddTags(tagIDs)
    }

    func removeTag(_ tagID: String, from boardID: String) async throws {
        record("remove \(tagID)")
        try await onRemove(tagID)
    }

    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws {
        record("moveTag \(tagID) after \(afterID ?? "-")")
        try await onMoveTag(tagID, afterID)
    }

    func tags(after cursor: String?) async throws -> SavedTagsPage {
        record("tags \(cursor ?? "-")")
        return try await onTags(cursor)
    }

    func search(_ query: String) async throws -> ProfileSearchResults {
        record("search \(query)")
        return try await onSearch(query)
    }
}

private let noPrompt = SharePrompt(accountID: nil, defaults: isolatedDefaults())

// MARK: - Labels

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

    @Test func theHeaderCountsFriendsAndBoardsOnceKnown() {
        #expect(ProfileScreen.subtitle(username: "ava", friends: 12, boards: 4) == "@ava · 12 friends · 4 boards")
        #expect(ProfileScreen.subtitle(username: "ava", friends: 1, boards: 1) == "@ava · 1 friend · 1 board")
        #expect(ProfileScreen.subtitle(username: "ava", friends: 0, boards: 0) == "@ava · 0 friends · 0 boards")
        #expect(ProfileScreen.subtitle(username: "ava", friends: nil, boards: 4) == "@ava · 4 boards")
        #expect(ProfileScreen.subtitle(username: "ava", friends: nil, boards: nil) == "@ava")
    }

    @Test func visibilityToasts() {
        #expect(BoardVisibility.friends.toast(boardName: "Summer linen") == "Summer linen is visible to friends.")
        #expect(BoardVisibility.private.toast(boardName: "Summer linen") == "Summer linen is private — only you can see it.")
    }

    @Test func boardLink() {
        #expect(BoardLink.url(boardID: "b1", base: nil) == nil)
        #expect(BoardLink.url(boardID: "b1", base: URL(string: "https://tag.example")!)?.absoluteString == "https://tag.example/b/b1")
    }

    @Test func boardNamesAreLimitedInUTF16Units() {
        let name = String(repeating: "a", count: 58) + "😀😀"
        let limited = NameBoardSheet.limited(name)
        #expect(limited == String(repeating: "a", count: 58) + "😀")
        #expect(limited.utf16.count == 60)
        #expect(NameBoardSheet.limited("Summer linen") == "Summer linen")
    }
}

// MARK: - LatestWrite

@MainActor
@Suite struct LatestWriteTests {
    @Test func sendsOnlyTheLatestValueAfterTheRunningWrite() async {
        let writer = LatestWrite(confirmed: 0)
        let gate = Gate()
        var sent: [Int] = []
        let send: (Int) async throws -> Int = { value in
            sent.append(value)
            if value == 1 { await gate.wait() }
            return value
        }
        let first = Task { await writer.request(1, send: send) { _, _ in } }
        await eventually { sent == [1] }

        await writer.request(2, send: send) { _, _ in }
        await writer.request(3, send: send) { _, _ in }
        #expect(writer.current == 3)
        gate.open()
        await first.value

        #expect(sent == [1, 3])
        #expect(writer.confirmed == 3)
        #expect(writer.wanted == nil)
    }

    @Test func aFailedWriteKeepsANewerValue() async {
        let writer = LatestWrite(confirmed: "private")
        let gate = Gate()
        var failures: [String] = []
        let send: (String) async throws -> String = { value in
            if value == "friends" {
                await gate.wait()
                throw Failed()
            }
            return value
        }
        let first = Task { await writer.request("friends", send: send) { value, _ in failures.append(value) } }
        await eventually { writer.isPending }

        await writer.request("private", send: send) { value, _ in failures.append(value) }
        gate.open()
        await first.value

        #expect(writer.current == "private")
        #expect(failures.isEmpty)
    }

    @Test func aReadNeverReplacesAPendingOrNewerValue() async {
        let writer = LatestWrite(confirmed: "private")
        let startedBefore = writer.version

        await writer.request("friends", send: { $0 }, failed: { _, _ in })
        writer.applyRead("private", startedAt: startedBefore)

        #expect(writer.current == "friends")
        writer.applyRead("private", startedAt: writer.version)
        #expect(writer.current == "private")
    }
}

// MARK: - Board

@MainActor
@Suite struct BoardModelTests {
    private func loadedModel(
        _ backend: FakeBackend,
        items ids: [String],
        visibility: BoardVisibility = .private,
        prompt: SharePrompt = noPrompt,
        boards: BoardsModel? = nil
    ) async -> BoardModel {
        let initial = summary(visibility: visibility, count: ids.count)
        backend.onBoard = { BoardContents(board: initial, items: items(ids)) }
        let model = BoardModel(
            board: initial,
            boards: boards ?? BoardsModel(backend: backend, defaults: isolatedDefaults()),
            backend: backend,
            sharePrompt: prompt,
            retryDelay: .zero
        )
        await model.load()
        return model
    }

    @Test func movingForwardPlacesItAfterTheTarget() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])

        await model.move("a", onto: "c")

        #expect(model.items.map(\.id) == ["b", "c", "a", "d"])
        #expect(backend.calls("moveTag") == ["moveTag a after c"])
    }

    @Test func movingBackPlacesItBeforeTheTarget() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])

        await model.move("d", onto: "a")

        #expect(model.items.map(\.id) == ["d", "a", "b", "c"])
        #expect(backend.calls("moveTag") == ["moveTag d after -"])
    }

    @Test func queuedMovesAreSentOneAtATimeFromTheCurrentOrder() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])
        let gate = Gate()
        backend.onMoveTag = { id, _ in if id == "a" { await gate.wait() } }

        let first = Task { await model.move("a", onto: "b") }
        await eventually { backend.calls("moveTag").count == 1 }
        await model.move("d", onto: "a")
        await model.move("c", onto: "b")
        #expect(backend.calls("moveTag").count == 1)
        gate.open()
        await first.value

        #expect(model.items.map(\.id) == ["c", "b", "d", "a"])
        #expect(backend.calls("moveTag") == ["moveTag a after b", "moveTag d after b", "moveTag c after -"])
    }

    @Test func aRetryReplacedByALaterMoveIsDropped() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])
        let gate = Gate()
        var attempts = 0
        backend.onMoveTag = { _, _ in
            attempts += 1
            if attempts == 1 {
                await gate.wait()
                throw Failed()
            }
        }

        let first = Task { await model.move("a", onto: "b") }
        await eventually { attempts == 1 }
        await model.move("a", onto: "c")
        gate.open()
        await first.value

        #expect(model.items.map(\.id) == ["b", "c", "a"])
        #expect(backend.calls("moveTag") == ["moveTag a after b", "moveTag a after c"])
        #expect(model.toast == nil)
    }

    @Test func repeatedMoveFailuresPutTheTagBackAndShowAToast() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b"])
        backend.onMoveTag = { _, _ in throw Failed() }

        await model.move("a", onto: "b")

        #expect(backend.calls("moveTag").count == BoardsModel.moveAttempts)
        #expect(model.items.map(\.id) == ["a", "b"])
        #expect(model.toast?.kind == .failure)
    }

    @Test func aFailedPullToRefreshSaysSoAndKeepsTheTags() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b"])
        backend.onBoard = { throw Failed() }

        await model.load()
        #expect(model.toast == nil)
        await model.load(quietly: false)

        #expect(model.toast?.message == "Couldn't refresh this board — try again")
        #expect(model.phase == .loaded)
        #expect(model.items.map(\.id) == ["a", "b"])
    }

    @Test func aFailedMovePutsOnlyThatTagBack() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])
        backend.onBoard = { throw Failed() }
        backend.onMoveTag = { id, _ in if id == "a" { throw Failed() } }

        let failing = Task { await model.move("a", onto: "b") }
        await eventually { backend.calls("moveTag").count == 1 }
        await model.move("d", onto: "c")
        await failing.value

        #expect(model.items.map(\.id) == ["a", "b", "d", "c"])
        #expect(model.toast?.kind == .failure)
    }

    @Test func draggingShowsEachPlaceAndSavesOnlyTheDrop() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c", "d"])

        #expect(model.pickUp("a"))
        model.drag(onto: "b")
        #expect(model.items.map(\.id) == ["b", "a", "c", "d"])
        model.drag(onto: "d")
        #expect(backend.calls("moveTag").isEmpty)
        await model.drop()

        #expect(model.items.map(\.id) == ["b", "c", "d", "a"])
        #expect(backend.calls("moveTag") == ["moveTag a after d"])
    }

    @Test func aTagDroppedWhereItWasSavesNothing() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b"])

        model.pickUp("a")
        model.drag(onto: "b")
        model.drag(onto: "b")
        await model.drop()

        #expect(model.items.map(\.id) == ["a", "b"])
        #expect(backend.calls("moveTag").isEmpty)
    }

    @Test func anInterruptedDragPutsTheTagBack() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])

        model.pickUp("b")
        model.drag(onto: "c")
        await model.cancelDrag()

        #expect(model.items.map(\.id) == ["a", "b", "c"])
        #expect(backend.calls("moveTag").isEmpty)
    }

    @Test func aRefreshDuringADragWaitsForTheDrop() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])

        model.pickUp("a")
        model.drag(onto: "c")
        await model.load()
        #expect(model.items.map(\.id) == ["b", "c", "a"])

        backend.onBoard = { BoardContents(board: summary(count: 3), items: items(["b", "c", "a"])) }
        await model.drop()
        #expect(model.items.map(\.id) == ["b", "c", "a"])
        #expect(backend.calls("board").count == 3)
    }

    @Test func aRefreshNeverOverwritesAMoveBeingSaved() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])
        let gate = Gate()
        backend.onMoveTag = { _, _ in await gate.wait() }

        let moving = Task { await model.move("a", onto: "c") }
        await eventually { backend.calls("moveTag").count == 1 }
        await model.load()
        #expect(model.items.map(\.id) == ["b", "c", "a"])
        gate.open()
        await moving.value
    }

    @Test func rapidVisibilitySwitchesEndOnTheLastOne() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a"])
        let gate = Gate()
        backend.onSetVisibility = { value in
            if value == .friends { await gate.wait() }
            return value
        }

        let first = Task { await model.toggleVisibility() }
        await eventually { backend.calls("visibility").count == 1 }
        await model.toggleVisibility()
        #expect(model.board.visibility == .private)
        gate.open()
        await first.value

        #expect(backend.calls("visibility") == ["visibility b1 friends", "visibility b1 private"])
        #expect(model.board.visibility == .private)
    }

    @Test func aLoadNeverOverwritesAPendingVisibility() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a"])
        let gate = Gate()
        backend.onSetVisibility = { value in
            await gate.wait()
            return value
        }

        let switching = Task { await model.toggleVisibility() }
        await eventually { backend.calls("visibility").count == 1 }
        await model.load()
        #expect(model.board.visibility == .friends)
        gate.open()
        await switching.value

        #expect(model.board.visibility == .friends)
    }

    @Test func aLoadThatStartedBeforeASwitchKeepsTheServersAnswer() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a"])
        let gate = Gate()
        backend.onBoard = {
            await gate.wait()
            return BoardContents(board: summary(count: 1), items: items(["a"]))
        }

        let loading = Task { await model.load() }
        await eventually { backend.calls("board").count == 2 }
        await model.toggleVisibility()
        gate.open()
        await loading.value

        #expect(model.board.visibility == .friends)
    }

    @Test func aFailedVisibilitySwitchGoesBack() async {
        let backend = FakeBackend()
        backend.onSetVisibility = { _ in throw Failed() }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        let model = await loadedModel(backend, items: ["a"], boards: boards)

        await model.toggleVisibility()

        #expect(model.board.visibility == .private)
        #expect(boards.toast?.kind == .failure)
    }

    @Test func shareWithFriendsNeverMakesABoardPrivate() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a"], visibility: .friends)

        await model.shareWithFriends()

        #expect(model.board.visibility == .friends)
        #expect(backend.calls("visibility").isEmpty)
    }

    @Test func removingRefreshesOnlyTheCover() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])
        backend.onBoard = {
            BoardContents(board: summary(name: "Old", visibility: .friends, count: 9, cover: ["c"]), items: items(["x"]))
        }

        await model.remove("a")

        #expect(model.items.map(\.id) == ["b", "c"])
        #expect(model.board.tagCount == 2)
        #expect(model.board.visibility == .private)
        #expect(model.board.name == "Summer linen")
        #expect(model.board.cover.map(\.key) == ["c"])
    }

    @Test func aTagAlreadyOffTheBoardCountsAsRemoved() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b"])
        backend.onRemove = { _ in throw BoardsError.notFound }

        await model.remove("a")

        #expect(model.items.map(\.id) == ["b"])
        #expect(model.board.tagCount == 1)
        #expect(model.toast == nil)
    }

    @Test func aFailedRemoveGoesBackOnce() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: ["a", "b", "c"])
        backend.onRemove = { _ in throw Failed() }

        await model.remove("b")

        #expect(model.items.map(\.id) == ["a", "b", "c"])
        #expect(model.board.tagCount == 3)
        #expect(model.toast?.kind == .failure)
    }

    @Test func aFailedRefreshKeepsAnEmptyBoard() async {
        let backend = FakeBackend()
        let model = await loadedModel(backend, items: [])
        backend.onBoard = { throw Failed() }

        await model.load()

        #expect(model.phase == .loaded)
    }

    @Test func aMissingBoardIsGone() async {
        let backend = FakeBackend()
        let model = BoardModel(
            board: summary(), boards: BoardsModel(backend: backend, defaults: isolatedDefaults()),
            backend: backend, sharePrompt: noPrompt, retryDelay: .zero
        )

        await model.load()

        #expect(model.phase == .gone)
    }

    @Test func theFirstTagsInTheFirstBoardOfferToShareOncePerAccount() async {
        let defaults = isolatedDefaults()
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("b1"), summary("b2")] }
        let model = await loadedModel(backend, items: [], prompt: SharePrompt(accountID: "u1", defaults: defaults))
        backend.onBoard = { BoardContents(board: summary(count: 2), items: items(["a", "b"])) }

        await model.add([tag("a"), tag("b")])

        #expect(model.toast?.message == "Added 2 Tags")
        #expect(model.offersShare)
        #expect(SharePrompt(accountID: "u1", defaults: defaults).isSettled)
        #expect(!SharePrompt(accountID: "u2", defaults: defaults).isSettled)
    }
}

// MARK: - Renaming

@MainActor
@Suite struct RenameBoardTests {
    private func editing(_ backend: FakeBackend) async -> (model: BoardModel, boards: BoardsModel) {
        backend.onBoards = { _ in [summary("b1", count: 1), summary("b2", name: "Desk")] }
        backend.onBoard = { BoardContents(board: summary(count: 1), items: items(["a"])) }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await boards.load()
        let model = BoardModel(board: boards.boards[0], boards: boards, backend: backend, sharePrompt: noPrompt)
        await model.load()
        model.startEditing()
        return (model, boards)
    }

    @Test func aNewNameShowsEverywhereAtOnceThenSaves() async {
        let backend = FakeBackend()
        let (model, boards) = await editing(backend)
        let gate = Gate()
        backend.onRename = { name in
            await gate.wait()
            return name
        }

        model.typeName("  Winter wool ")
        let saving = Task { await model.finishEditing() }
        await eventually { backend.calls("rename").count == 1 }

        #expect(!model.isEditing)
        #expect(model.board.name == "Winter wool")
        #expect(boards.boards.map(\.name) == ["Winter wool", "Desk"])
        #expect(boards.renames == 0)
        gate.open()
        await saving.value
        #expect(backend.calls("rename") == ["rename b1 Winter wool"])
        #expect(boards.renames == 1)
        #expect(boards.toast == nil)
    }

    @Test(arguments: ["", "   "])
    func anEmptyNameIsNeverSaved(name: String) async {
        let backend = FakeBackend()
        let (model, _) = await editing(backend)

        model.typeName(name)
        #expect(!model.canFinishEditing)
        await model.finishEditing()
        #expect(model.isEditing)

        await model.saveName()
        #expect(model.nameDraft == nil)
        #expect(model.canFinishEditing)
        #expect(model.board.name == "Summer linen")
        #expect(backend.calls("rename").isEmpty)
    }

    @Test func anUnchangedNameSavesNothing() async {
        let backend = FakeBackend()
        let (model, _) = await editing(backend)

        model.typeName("Summer")
        model.typeName("Summer linen ")
        await model.finishEditing()

        #expect(!model.isEditing)
        #expect(model.board.name == "Summer linen")
        #expect(backend.calls("rename").isEmpty)
    }

    @Test func aNameTooLongIsCut() async {
        let backend = FakeBackend()
        let (model, _) = await editing(backend)

        model.typeName(String(repeating: "a", count: 75))
        #expect(!model.fitName(after: nil))
        #expect(model.nameDraft == String(repeating: "a", count: 60))
        await model.finishEditing()

        #expect(model.board.name == String(repeating: "a", count: 60))
        #expect(backend.calls("rename") == ["rename b1 \(String(repeating: "a", count: 60))"])
    }

    @Test func pastedLineBreaksBecomeSpaces() async {
        let (model, _) = await editing(FakeBackend())

        model.typeName("Winter\r\nwool")
        #expect(!model.fitName(after: nil))

        #expect(model.nameDraft == "Winter wool")
    }

    @Test func returnFinishesTheNameWithoutChangingIt() async {
        let (model, _) = await editing(FakeBackend())

        model.typeName("Summer\n linen")
        #expect(model.fitName(after: nil))
        #expect(model.nameDraft == "Summer linen")

        model.typeName("Winter wool")
        model.typeName("Winter wool\n")
        #expect(model.fitName(after: "Winter wool"))
        #expect(model.nameDraft == "Winter wool")
    }

    @Test func aFailedSaveBringsTheOldNameBackWithAMessage() async {
        let backend = FakeBackend()
        let (model, boards) = await editing(backend)
        backend.onRename = { _ in throw Failed() }

        model.typeName("Winter wool")
        await model.finishEditing()

        #expect(model.board.name == "Summer linen")
        #expect(boards.boards.map(\.name) == ["Summer linen", "Desk"])
        #expect(boards.toast?.message == "Couldn't rename the board — try again")
        #expect(boards.renames == 0)
    }

    @Test func aLoadNeverOverwritesANameBeingSavedOrTyped() async {
        let backend = FakeBackend()
        let (model, boards) = await editing(backend)
        let gate = Gate()
        backend.onRename = { name in
            await gate.wait()
            return name
        }

        model.typeName("Winter wool")
        let saving = Task { await model.saveName() }
        await eventually { backend.calls("rename").count == 1 }
        model.typeName("Winter wool coats")
        await model.load()
        await boards.load()

        #expect(model.board.name == "Winter wool")
        #expect(boards.boards[0].name == "Winter wool")
        #expect(model.nameDraft == "Winter wool coats")
        gate.open()
        await saving.value
        #expect(model.board.name == "Winter wool")
    }
}

// MARK: - Share prompt

@MainActor
@Suite struct SharePromptTests {
    @Test func notOfferedWhenAnotherBoardAlreadyHoldsTags() async {
        let prompt = SharePrompt(accountID: "u1", defaults: isolatedDefaults())

        let offered = await prompt.offer(for: summary(count: 1), previousCount: 0) { true }

        #expect(!offered)
        #expect(prompt.isSettled)
    }

    @Test func neverOfferedWithoutAnAccount() async {
        let offered = await noPrompt.offer(for: summary(count: 1), previousCount: 0) { false }

        #expect(!offered)
    }

    @Test func notOfferedForAFriendsVisibleBoard() async {
        let prompt = SharePrompt(accountID: "u1", defaults: isolatedDefaults())

        let offered = await prompt.offer(for: summary(visibility: .friends, count: 1), previousCount: 0) { false }

        #expect(!offered)
    }
}

// MARK: - Boards

@MainActor
@Suite struct BoardsModelTests {
    @Test func aFailedVisibilitySwitchGoesBackForThatBoardOnly() async {
        let backend = FakeBackend()
        var server: [String: BoardVisibility] = ["b1": .private, "b2": .private]
        backend.onBoards = { _ in [summary("b1", visibility: server["b1"]!), summary("b2", name: "Desk setup", visibility: server["b2"]!)] }
        let gate = Gate()
        backend.onSetVisibility = { value in
            await gate.wait()
            throw Failed()
        }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        let first = Task { await model.toggleVisibility(of: "b2") }
        await eventually { backend.calls("visibility").count == 1 }
        backend.onSetVisibility = { value in
            server["b1"] = value
            return value
        }
        await model.toggleVisibility(of: "b1")
        gate.open()
        await first.value
        await eventually { backend.calls("boards").count == 2 }

        #expect(model.boards.map(\.visibility) == [.friends, .private])
        #expect(model.toast?.kind == .failure)
    }

    @Test func movingABoardSendsTheBoardBeforeIt() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c"].map { summary($0) } }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        #expect(model.boards.map(\.id) == ["b", "c", "a"])
        #expect(backend.calls("moveBoard") == ["moveBoard a after c"])
    }

    @Test func aFailedBoardMoveKeepsLaterMoves() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c", "d"].map { summary($0) } }
        let gate = Gate()
        backend.onMoveBoard = { id, _ in
            guard id == "a" else { return }
            await gate.wait()
            throw Failed()
        }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults(), retryDelay: .zero)
        await model.load()

        let first = Task { await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 4) }
        await eventually { backend.calls("moveBoard").count == 1 }
        await model.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        gate.open()
        await first.value

        #expect(model.boards.map(\.id) == ["a", "d", "b", "c"])
        #expect(backend.calls("moveBoard") == ["moveBoard a after d", "moveBoard a after c", "moveBoard a after c", "moveBoard d after a"])
        #expect(model.toast?.kind == .failure)
    }

    @Test func aFailedBoardMoveKeepsTheNewOrderAndTriesAgain() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c"].map { summary($0) } }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults(), retryDelay: .zero)
        await model.load()
        var orders: [[String]] = []
        backend.onMoveBoard = { _, _ in
            orders.append(model.boards.map(\.id))
            if orders.count < BoardsModel.moveAttempts { throw Failed() }
        }

        await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        #expect(orders == Array(repeating: ["b", "c", "a"], count: BoardsModel.moveAttempts))
        #expect(model.boards.map(\.id) == ["b", "c", "a"])
        #expect(model.toast == nil)
    }

    @Test func repeatedBoardMoveFailuresPutTheBoardBackAndShowAToast() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c"].map { summary($0) } }
        backend.onMoveBoard = { _, _ in throw Failed() }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults(), retryDelay: .zero)
        await model.load()

        await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)

        #expect(backend.calls("moveBoard").count == BoardsModel.moveAttempts)
        #expect(model.boards.map(\.id) == ["a", "b", "c"])
        #expect(model.toast?.message == "Couldn't save the new order — try again")
    }

    @Test func aFailedPullToRefreshSaysSoAndKeepsTheBoards() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("a")] }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()
        backend.onBoards = { _ in throw Failed() }

        await model.load()
        #expect(model.toast == nil)
        await model.load(quietly: false)

        #expect(model.toast?.message == "Couldn't refresh your boards — try again")
        #expect(model.phase == .loaded)
        #expect(model.boards.map(\.id) == ["a"])
    }

    @Test func aFailedSortSwitchGoesBack() async {
        let backend = FakeBackend()
        backend.onBoards = { sort in
            guard sort == .recent else { throw Failed() }
            return [summary("a")]
        }
        let defaults = isolatedDefaults()
        let model = BoardsModel(backend: backend, defaults: defaults)
        await model.load()

        await model.switchSort(to: .custom)

        #expect(model.sort == .recent)
        #expect(model.loadedSort == .recent)
        #expect(!model.canReorder)
        #expect(model.toast?.kind == .failure)
        #expect(defaults.string(forKey: BoardsModel.sortKey) == nil)
    }

    @Test func reorderOpensOnlyOnceTheCustomOrderLoaded() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("a")] }
        let gate = Gate()
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()
        backend.onBoards = { _ in
            await gate.wait()
            return [summary("a")]
        }

        let switching = Task { await model.switchSort(to: .custom) }
        await eventually { model.sort == .custom }
        #expect(!model.canReorder)
        gate.open()
        await switching.value

        #expect(model.canReorder)
    }

    @Test func aFailedRefreshKeepsAnEmptyList() async {
        let backend = FakeBackend()
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()
        backend.onBoards = { _ in throw Failed() }

        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.boards.isEmpty)
    }

    @Test func aFailedCreateReturnsNothing() async {
        let backend = FakeBackend()
        backend.onCreate = { _ in throw Failed() }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())

        let created = await model.create(name: "Spring trip", visibility: .private)

        #expect(created == nil)
        #expect(model.boards.isEmpty)
    }

    @Test func aFailedDeleteKeepsTheBoard() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("a"), summary("b")] }
        backend.onDelete = { _ in throw Failed() }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        #expect(await !model.delete(summary("a")))

        #expect(model.boards.map(\.id) == ["a", "b"])
        #expect(!model.wasDeleted("a"))
        #expect(model.toast == nil)
    }

    @Test func movingABoardThatIsDeletedMeanwhileShowsNoError() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c"].map { summary($0) } }
        let moveGate = Gate()
        backend.onMoveBoard = { _, _ in
            await moveGate.wait()
            throw BoardsError.notFound
        }
        let deleteGate = Gate()
        backend.onDelete = { _ in await deleteGate.wait() }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        let move = Task { await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3) }
        await eventually { backend.calls("moveBoard").count == 1 }
        let deletion = Task { await model.delete(summary("a")) }
        await eventually { backend.calls("delete").count == 1 }
        moveGate.open()
        deleteGate.open()
        await move.value

        #expect(await deletion.value)
        #expect(model.boards.map(\.id) == ["b", "c"])
        #expect(model.toast?.kind == .success)
        #expect(backend.calls("moveBoard").count == 1)
    }

    @Test func aMoveAfterADeletedBoardGoesAfterTheNextOneLeft() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c", "d"].map { summary($0) } }
        let gate = Gate()
        backend.onMoveBoard = { _, after in
            guard after == "c" else { return }
            await gate.wait()
            throw BoardsError.notFound
        }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults(), retryDelay: .zero)
        await model.load()

        let move = Task { await model.move(fromOffsets: IndexSet(integer: 0), toOffset: 3) }
        await eventually { backend.calls("moveBoard").count == 1 }
        #expect(await model.delete(summary("c")))
        gate.open()
        await move.value

        #expect(model.boards.map(\.id) == ["b", "a", "d"])
        #expect(backend.calls("moveBoard") == ["moveBoard a after c", "moveBoard a after b"])
        #expect(model.toast?.kind == .success)
    }

    @Test func aFailedMoveGoesBackBelowTheNextBoardLeft() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in ["a", "b", "c", "d"].map { summary($0) } }
        let gate = Gate()
        backend.onMoveBoard = { _, _ in
            await gate.wait()
            throw Failed()
        }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults(), retryDelay: .zero)
        await model.load()

        let move = Task { await model.move(fromOffsets: IndexSet(integer: 2), toOffset: 4) }
        await eventually { backend.calls("moveBoard").count == 1 }
        #expect(await model.delete(summary("b")))
        gate.open()
        await move.value

        #expect(model.boards.map(\.id) == ["a", "c", "d"])
        #expect(model.toast?.kind == .failure)
    }

    @Test(arguments: [
        ("Summer linen", "Deleted Summer linen. Its Tags are still in your Tags."),
        ("Living room ideas", "Deleted Living room… Its Tags are still in your Tags."),
        (String(repeating: "W", count: 60), "Deleted WWWWWWWWWWW… Its Tags are still in your Tags."),
    ])
    func theDeletedToastShortensOnlyTheName(name: String, message: String) {
        #expect(BoardsModel.deletedMessage(summary("a", name: name, count: 2)) == message)
    }

    @Test func aBoardAlreadyGoneCountsAsDeleted() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("a"), summary("b")] }
        backend.onDelete = { _ in throw BoardsError.notFound }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        #expect(await model.delete(summary("a")))

        #expect(model.boards.map(\.id) == ["b"])
        #expect(model.toast?.kind == .success)
    }

    @Test func aBoardJustCreatedAndDeletedStaysGoneAfterAnOlderFetch() async {
        let backend = FakeBackend()
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()
        let gate = Gate()
        backend.onBoards = { _ in
            await gate.wait()
            return []
        }
        let fetch = Task { await model.load() }
        await eventually { backend.calls("boards").count == 2 }
        let created = await model.create(name: "Spring trip", visibility: .private)!

        #expect(await model.delete(created))
        gate.open()
        await fetch.value

        #expect(model.boards.isEmpty)
    }

    @Test func aNewBoardGoesFirst() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("b1")] }
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await model.load()

        let created = await model.create(name: "Spring trip", visibility: .private)

        #expect(created?.name == "Spring trip")
        #expect(model.boards.first?.name == "Spring trip")
    }

    @Test(arguments: BoardVisibility.allCases)
    func aNewBoardIsCreatedWithThePickedVisibilityInOneCall(visibility: BoardVisibility) async {
        let backend = FakeBackend()
        let model = BoardsModel(backend: backend, defaults: isolatedDefaults())

        let created = await model.create(name: "Spring trip", visibility: visibility)

        #expect(created?.visibility == visibility)
        #expect(model.boards.first?.visibility == visibility)
        #expect(backend.calls("create") == ["create Spring trip \(visibility.rawValue)"])
        #expect(backend.calls("visibility").isEmpty)
    }

    @Test func theChoiceSaysWhoCanSeeTheBoard() {
        #expect(BoardVisibility.allCases.map(\.cardLabel) == ["Private", "Friends"])
        #expect(BoardVisibility.private.choiceCaption == "Only you can see it. You can change this anytime.")
        #expect(BoardVisibility.friends.choiceCaption == "Your friends can see it. You can change this anytime.")
    }
}

// MARK: - Tags

@MainActor
@Suite struct SavedTagsModelTests {
    private func pages(_ backend: FakeBackend, _ pages: [String: SavedTagsPage]) {
        backend.onTags = { cursor in pages[cursor ?? "-"] ?? SavedTagsPage(tags: [], nextCursor: nil) }
    }

    @Test func loadsMorePagesWithoutRepeats() async {
        let backend = FakeBackend()
        pages(backend, [
            "-": SavedTagsPage(tags: [tag("a"), tag("b")], nextCursor: "b"),
            "b": SavedTagsPage(tags: [tag("b"), tag("c")], nextCursor: nil),
        ])
        let model = SavedTagsModel(backend: backend)

        await model.load()
        #expect(model.hasMore)
        await model.loadMore()

        #expect(model.tags.map(\.id) == ["a", "b", "c"])
        #expect(!model.hasMore)
    }

    @Test func aRefreshKeepsTheListLength() async {
        let backend = FakeBackend()
        pages(backend, [
            "-": SavedTagsPage(tags: [tag("a"), tag("b")], nextCursor: "b"),
            "b": SavedTagsPage(tags: [tag("c"), tag("d")], nextCursor: "d"),
            "d": SavedTagsPage(tags: [tag("e")], nextCursor: nil),
        ])
        let model = SavedTagsModel(backend: backend)
        await model.load()
        await model.loadMore()

        await model.load()

        #expect(model.tags.map(\.id) == ["a", "b", "c", "d"])
        #expect(model.hasMore)
    }

    @Test func aPageThatArrivesAfterARefreshIsDropped() async {
        let backend = FakeBackend()
        let gate = Gate()
        backend.onTags = { cursor in
            if cursor == "b" {
                await gate.wait()
                return SavedTagsPage(tags: [tag("stale")], nextCursor: nil)
            }
            return SavedTagsPage(tags: [tag("a"), tag("b")], nextCursor: "b")
        }
        let model = SavedTagsModel(backend: backend)
        await model.load()

        let more = Task { await model.loadMore() }
        await eventually { backend.calls("tags b").count == 1 }
        await model.load()
        gate.open()
        let appended = await more.value

        #expect(!appended)
        #expect(model.tags.map(\.id) == ["a", "b"])
    }

    @Test func aFailedPullToRefreshSaysSoAndKeepsTheTags() async {
        let backend = FakeBackend()
        backend.onTags = { _ in SavedTagsPage(tags: [tag("a")], nextCursor: nil) }
        let model = SavedTagsModel(backend: backend)
        await model.load()
        backend.onTags = { _ in throw Failed() }

        await model.load()
        #expect(model.toast == nil)
        await model.load(quietly: false)

        #expect(model.toast?.message == "Couldn't refresh your Tags — try again")
        #expect(model.phase == .loaded)
        #expect(model.tags.map(\.id) == ["a"])
    }

    @Test func aFailedRefreshKeepsAnEmptyList() async {
        let backend = FakeBackend()
        let model = SavedTagsModel(backend: backend)
        await model.load()
        backend.onTags = { _ in throw Failed() }

        await model.load()

        #expect(model.phase == .loaded)
    }
}

// MARK: - Add Tags

@MainActor
@Suite struct AddTagsModelTests {
    private func backend(pages: [String: SavedTagsPage]) -> FakeBackend {
        let backend = FakeBackend()
        backend.onTags = { cursor in pages[cursor ?? "-"] ?? SavedTagsPage(tags: [], nextCursor: nil) }
        return backend
    }

    @Test func keepsLoadingUntilATagCanBePicked() async {
        let onBoard = [("b1", "Summer linen")]
        let backend = backend(pages: [
            "-": SavedTagsPage(tags: [tag("t1", boards: onBoard)], nextCursor: "1"),
            "1": SavedTagsPage(tags: [tag("t2", boards: onBoard)], nextCursor: "2"),
            "2": SavedTagsPage(tags: [tag("t3")], nextCursor: "3"),
        ])
        let model = AddTagsModel(boardID: "b1", backend: backend)

        await model.load()

        #expect(model.candidates.map(\.id) == ["t3"])
        #expect(backend.calls("tags") == ["tags -", "tags 1", "tags 2"])
    }

    @Test func aSearchKeepsLoadingUntilItMatchesOrRunsOut() async {
        let tote = SavedTag(
            id: "t9",
            product: ProductCard(id: "p9", title: "Canvas tote", store: "Bag Co", price: nil, image: nil, available: true),
            boardNames: [], boardIDs: []
        )
        let backend = backend(pages: [
            "-": SavedTagsPage(tags: [tag("t1")], nextCursor: "1"),
            "1": SavedTagsPage(tags: [tag("t2")], nextCursor: "2"),
            "2": SavedTagsPage(tags: [tote], nextCursor: nil),
        ])
        let model = AddTagsModel(boardID: "b1", backend: backend)
        await model.load()
        #expect(model.mayHaveMore)

        model.query = "tote"
        await model.loadMoreCandidates()

        #expect(model.candidates.map(\.id) == ["t9"])
        model.query = "nothing like this"
        await model.loadMoreCandidates()
        #expect(model.candidates.isEmpty)
        #expect(!model.mayHaveMore)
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

// MARK: - Second review

/// A server that keeps an order and places a moved id right after another, as `PUT …/position` does.
@MainActor
private final class OrderedServer {
    private(set) var order: [String]

    init(_ order: [String]) {
        self.order = order
    }

    func place(_ id: String, after: String?) {
        order.removeAll { $0 == id }
        let index = after.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        order.insert(id, at: index)
    }
}

@MainActor
@Suite struct SecondReviewTests {
    @Test func afterAFailedWriteTheNextValueIsAlwaysSent() async {
        let writer = LatestWrite(confirmed: "private")
        var sent: [String] = []

        await writer.request("friends", send: { _ in throw Failed() }, failed: { _, _ in })
        #expect(writer.current == "private")
        #expect(!writer.isConfirmedKnown)
        await writer.request("private", send: { sent.append($0); return $0 }, failed: { _, _ in })

        #expect(sent == ["private"])
        #expect(writer.isConfirmedKnown)
    }

    @Test func aLostVisibilityAnswerIsCorrectedFromTheServer() async {
        let backend = FakeBackend()
        var server: BoardVisibility = .private
        backend.onBoards = { _ in [summary("b1", visibility: server)] }
        backend.onSetVisibility = { value in
            server = value
            throw Failed()
        }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await boards.load()

        await boards.toggleVisibility(of: "b1")
        await eventually { boards.boards.first?.visibility == .friends }

        #expect(server == .friends)
        #expect(boards.boards.first?.visibility == .friends)
    }

    @Test func theBoardScreenAndItsCardShareOneWriter() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("b1")] }
        backend.onBoard = { BoardContents(board: summary("b1"), items: []) }
        var inFlight = 0
        var mostInFlight = 0
        let gate = Gate()
        backend.onSetVisibility = { value in
            inFlight += 1
            mostInFlight = max(mostInFlight, inFlight)
            if value == .friends { await gate.wait() }
            inFlight -= 1
            return value
        }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await boards.load()
        let model = BoardModel(board: summary("b1"), boards: boards, backend: backend, sharePrompt: noPrompt, retryDelay: .zero)
        await model.load()

        let first = Task { await model.toggleVisibility() }
        await eventually { backend.calls("visibility").count == 1 }
        await boards.toggleVisibility(of: "b1")
        #expect(model.board.visibility == .private)
        gate.open()
        await first.value

        #expect(mostInFlight == 1)
        #expect(backend.calls("visibility") == ["visibility b1 friends", "visibility b1 private"])
        #expect(model.board.visibility == .private)
        #expect(boards.boards.first?.visibility == .private)
    }

    @Test func updateFromTheBoardScreenNeverConfirmsAnUnsavedVisibility() async {
        let backend = FakeBackend()
        backend.onBoards = { _ in [summary("b1")] }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await boards.load()

        boards.update(summary("b1", visibility: .friends, count: 3))

        #expect(boards.boards.first?.visibility == .private)
        #expect(boards.boards.first?.tagCount == 3)
    }

    @Test func fastTagMovesEndWithTheServerInTheScreensOrder() async {
        let backend = FakeBackend()
        let ids = ["a", "b", "c", "d", "e"]
        let server = OrderedServer(ids)
        let gate = Gate()
        var first = true
        backend.onBoard = { BoardContents(board: summary(count: 5), items: items(ids)) }
        backend.onMoveTag = { id, after in
            if first {
                first = false
                await gate.wait()
            }
            server.place(id, after: after)
        }
        let model = BoardModel(
            board: summary(count: 5), boards: BoardsModel(backend: backend, defaults: isolatedDefaults()),
            backend: backend, sharePrompt: noPrompt, retryDelay: .zero
        )
        await model.load()

        let moving = Task { await model.move("e", onto: "d") }
        await eventually { backend.calls("moveTag").count == 1 }
        await model.move("e", onto: "a")
        await model.move("d", onto: "b")
        await model.move("d", onto: "e")
        gate.open()
        await moving.value

        #expect(server.order == model.items.map(\.id))
    }

    @Test func fastBoardMovesEndWithTheServerInTheScreensOrder() async {
        let backend = FakeBackend()
        let ids = ["a", "b", "c", "d", "e"]
        let server = OrderedServer(ids)
        let gate = Gate()
        var first = true
        backend.onBoards = { _ in ids.map { summary($0) } }
        backend.onMoveBoard = { id, after in
            if first {
                first = false
                await gate.wait()
            }
            server.place(id, after: after)
        }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())
        await boards.load()
        func move(_ id: String, onto target: String) async {
            let order = boards.boards.map(\.id)
            let from = order.firstIndex(of: id)!
            let to = order.firstIndex(of: target)!
            await boards.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }

        let moving = Task { await move("e", onto: "d") }
        await eventually { backend.calls("moveBoard").count == 1 }
        await move("e", onto: "a")
        await move("d", onto: "b")
        await move("d", onto: "e")
        gate.open()
        await moving.value

        #expect(server.order == boards.boards.map(\.id))
    }

    @Test func aLoadSkippedForAMoveRunsAgainOnceTheMoveIsSaved() async {
        let backend = FakeBackend()
        var serverItems = ["a", "b"]
        backend.onBoard = { BoardContents(board: summary(count: serverItems.count), items: items(serverItems)) }
        let gate = Gate()
        backend.onMoveTag = { _, _ in
            await gate.wait()
            serverItems = ["b", "a", "c"]
        }
        let model = BoardModel(
            board: summary(count: 2), boards: BoardsModel(backend: backend, defaults: isolatedDefaults()),
            backend: backend, sharePrompt: noPrompt, retryDelay: .zero
        )
        await model.load()

        let moving = Task { await model.move("a", onto: "b") }
        await eventually { backend.calls("moveTag").count == 1 }
        await model.load()
        #expect(model.items.map(\.id) == ["b", "a"])
        gate.open()
        await moving.value

        #expect(model.items.map(\.id) == ["b", "a", "c"])
    }

    @Test func aBoardCreatedWhileAFetchIsOutIsKept() async {
        let backend = FakeBackend()
        let gate = Gate()
        backend.onBoards = { _ in
            await gate.wait()
            return [summary("old")]
        }
        let boards = BoardsModel(backend: backend, defaults: isolatedDefaults())

        let loading = Task { await boards.load() }
        await eventually { backend.calls("boards").count == 1 }
        boards.insert(created: summary("new", name: "Spring trip"))
        gate.open()
        await loading.value

        #expect(boards.boards.map(\.id) == ["new", "old"])
    }

    @Test func asecondLoadMoreWaitsForTheRunningOne() async {
        let backend = FakeBackend()
        let gate = Gate()
        backend.onTags = { cursor in
            guard cursor == "1" else { return SavedTagsPage(tags: [tag("a")], nextCursor: "1") }
            await gate.wait()
            return SavedTagsPage(tags: [tag("b")], nextCursor: nil)
        }
        let model = SavedTagsModel(backend: backend)
        await model.load()

        let first = Task { await model.loadMore() }
        await eventually { backend.calls("tags 1").count == 1 }
        let second = Task { await model.loadMore() }
        for _ in 0..<20 { await Task.yield() }
        gate.open()

        #expect(await first.value)
        #expect(await second.value)
        #expect(backend.calls("tags 1").count == 1)
        #expect(model.tags.map(\.id) == ["a", "b"])
    }

    @Test func thePickerShowsRetryWhenAPageFails() async {
        let backend = FakeBackend()
        let onBoard = [("b1", "Summer linen")]
        backend.onTags = { cursor in
            guard cursor == "1" else { return SavedTagsPage(tags: [tag("t1", boards: onBoard)], nextCursor: "1") }
            throw Failed()
        }
        let model = AddTagsModel(boardID: "b1", backend: backend)

        await model.load()

        #expect(model.failed)
        #expect(model.candidates.isEmpty)
        backend.onTags = { _ in SavedTagsPage(tags: [tag("t2")], nextCursor: nil) }
        await model.loadMoreCandidates()
        #expect(!model.failed)
        #expect(model.candidates.map(\.id) == ["t2"])
    }

    @Test func scrollingKeepsPagingPastAPageWithNoMatch() async {
        let onBoard = [("b1", "Summer linen")]
        let backend = FakeBackend()
        let pages: [String: SavedTagsPage] = [
            "-": SavedTagsPage(tags: [tag("t1")], nextCursor: "1"),
            "1": SavedTagsPage(tags: [tag("t2", boards: onBoard)], nextCursor: "2"),
            "2": SavedTagsPage(tags: [tag("t3")], nextCursor: nil),
        ]
        backend.onTags = { cursor in pages[cursor ?? "-"]! }
        let model = AddTagsModel(boardID: "b1", backend: backend)
        await model.load()
        #expect(model.candidates.map(\.id) == ["t1"])

        await model.loadMoreCandidates()

        #expect(model.candidates.map(\.id) == ["t1", "t3"])
        #expect(!model.mayHaveMore)
    }
}

// MARK: - Profile search

@MainActor
@Suite struct ProfileSearchModelTests {
    private let backend = FakeBackend()

    private func found(_ id: String) -> ProfileSearchResults {
        ProfileSearchResults(tags: [tag(id)], boards: [summary(id)])
    }

    @Test func searchesOnceTypingPauses() async {
        backend.onSearch = { self.found($0) }
        let model = ProfileSearchModel(backend: backend, pause: .milliseconds(100))
        for text in ["l", "li", "linen", "linen "] { model.text = text }
        #expect(model.phase == .loading)
        #expect(backend.calls.isEmpty)
        while model.phase == .loading { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(backend.calls == ["search linen"])
        #expect(model.query == "linen")
        #expect(model.results == found("linen"))
    }

    @Test func submitSearchesAtOnceAndOnlyWhenNeeded() async {
        let model = ProfileSearchModel(backend: backend, pause: .seconds(60))
        await model.submit()
        model.text = "linen"
        await model.submit()
        await model.submit()
        #expect(model.phase == .loaded)
        #expect(backend.calls == ["search linen"])
    }

    @Test func aLateAnswerNeverReplacesANewerOne() async {
        let slow = Gate()
        backend.onSearch = { query in
            if query == "lin" { await slow.wait() }
            return self.found(query)
        }
        let model = ProfileSearchModel(backend: backend, pause: .seconds(60))
        model.text = "lin"
        let first = Task { await model.submit() }
        await eventually { backend.calls == ["search lin"] }
        model.text = "linen"
        await model.submit()
        slow.open()
        await first.value
        #expect(model.query == "linen")
        #expect(model.results == found("linen"))
    }

    @Test func aLateFailureNeverHidesNewerResults() async {
        let slow = Gate()
        backend.onSearch = { query in
            guard query == "lin" else { return self.found(query) }
            await slow.wait()
            throw Failed()
        }
        let model = ProfileSearchModel(backend: backend, pause: .seconds(60))
        model.text = "lin"
        let first = Task { await model.submit() }
        await eventually { backend.calls == ["search lin"] }
        model.text = "linen"
        await model.submit()
        slow.open()
        await first.value
        #expect(model.phase == .loaded)
    }

    @Test func clearingTheTextReturnsToTheStartAndDropsTheAnswerOnItsWay() async {
        let slow = Gate()
        backend.onSearch = { query in
            await slow.wait()
            return self.found(query)
        }
        let model = ProfileSearchModel(backend: backend, pause: .seconds(60))
        model.text = "linen"
        let search = Task { await model.submit() }
        await eventually { backend.calls == ["search linen"] }
        model.text = " "
        slow.open()
        await search.value
        #expect(model.phase == .start)
        #expect(model.results.isEmpty)
    }

    @Test func aFailedSearchCanBeRetriedAndAFailedRefreshKeepsTheResults() async {
        backend.onSearch = { _ in throw Failed() }
        let model = ProfileSearchModel(backend: backend, pause: .seconds(60))
        model.text = "linen"
        await model.submit()
        #expect(model.phase == .failed)
        backend.onSearch = { self.found($0) }
        await model.submit()
        #expect(model.phase == .loaded)
        backend.onSearch = { _ in throw Failed() }
        await model.refresh()
        #expect(model.phase == .loaded)
        #expect(model.results == found("linen"))
        model.text = "denim"
        await model.submit()
        #expect(model.phase == .failed)
    }
}

@MainActor
@Suite struct RecentlyViewedTests {
    @Test func keepsTheNewestFirstWithoutRepeatsPerAccount() {
        let defaults = isolatedDefaults()
        let recents = RecentlyViewed(accountID: "a", defaults: defaults)
        for index in 0..<15 { recents.add(product("\(index)")) }
        var fresh = product("10")
        fresh.tagged = true
        recents.add(fresh)
        #expect(recents.products.count == RecentlyViewed.limit)
        #expect(recents.products.prefix(3) == [product("10"), product("14"), product("13")])
        #expect(RecentlyViewed(accountID: "a", defaults: defaults).products == recents.products)
        #expect(RecentlyViewed(accountID: "b", defaults: defaults).products.isEmpty)
    }

    @Test func neverStoresWhetherAProductIsTagged() throws {
        let defaults = isolatedDefaults()
        var tagged = product("1")
        tagged.tagged = true
        RecentlyViewed(accountID: "a", defaults: defaults).add(tagged)

        let stored = try #require(defaults.data(forKey: RecentlyViewed.keyPrefix + "a"))
        #expect(!String(decoding: stored, as: UTF8.self).contains("tagged"))
        #expect(RecentlyViewed(accountID: "a", defaults: defaults).products == [product("1")])
    }

    @Test func forgetsADeletedAccountOnly() {
        let defaults = isolatedDefaults()
        let deleted = UUID()
        RecentlyViewed(accountID: deleted.uuidString.lowercased(), defaults: defaults).add(product("1"))
        RecentlyViewed(accountID: "b", defaults: defaults).add(product("2"))
        RecentlyViewed.forget(accountID: deleted.uuidString, defaults: defaults)
        #expect(RecentlyViewed(accountID: deleted.uuidString.lowercased(), defaults: defaults).products.isEmpty)
        #expect(RecentlyViewed(accountID: "b", defaults: defaults).products == [product("2")])
    }
}

// MARK: - Dragging a Tag

@MainActor
@Suite struct TagDragTests {
    private let start = ContinuousClock.now

    private func twoColumns() -> TagDrag {
        let drag = TagDrag()
        drag.viewport = 100...800
        drag.gridOrigin = { CGPoint(x: 10, y: 100) }
        for (index, id) in ["a", "b", "c", "d"].enumerated() {
            drag.setFrame(CGRect(x: CGFloat(index % 2) * 200, y: CGFloat(index / 2) * 250, width: 190, height: 240), of: id)
        }
        return drag
    }

    @Test func onlyACardsTopLeadingCornerPicksItUp() {
        let drag = twoColumns()

        #expect(drag.handle(at: CGPoint(x: 30, y: 120)) == "a")
        #expect(drag.handle(at: CGPoint(x: 230, y: 370)) == "d")
        #expect(drag.handle(at: CGPoint(x: 100, y: 220)) == nil)
        #expect(drag.handle(at: CGPoint(x: 180, y: 120)) == nil)
    }

    @Test func aHandleIsWhereTheGridIsDrawnNow() {
        let drag = twoColumns()

        drag.gridOrigin = { CGPoint(x: 10, y: 160) }

        #expect(drag.handle(at: CGPoint(x: 30, y: 180)) == "a")
        #expect(drag.handle(at: CGPoint(x: 30, y: 120)) == nil)
    }

    @Test func theHeldTagTakesAPlaceOnceUntilTheFingerMovesOn() {
        let drag = twoColumns()
        drag.pickUp("a", at: CGPoint(x: 30, y: 120))

        drag.move(to: CGPoint(x: 300, y: 200))
        #expect(drag.target(lastID: "d", now: start) == "b")
        drag.move(to: CGPoint(x: 300, y: 230))
        #expect(drag.target(lastID: "d", now: start + .seconds(1)) == nil)
        drag.move(to: CGPoint(x: 300, y: 450))
        #expect(drag.target(lastID: "d", now: start + .seconds(1)) == "d")
    }

    @Test func aStillFingerNeverMovesTheTagTwice() {
        let drag = twoColumns()
        drag.pickUp("a", at: CGPoint(x: 30, y: 120))
        drag.move(to: CGPoint(x: 300, y: 200))
        #expect(drag.target(lastID: "d", now: start) == "b")

        drag.setFrame(CGRect(x: 200, y: 0, width: 190, height: 240), of: "c")
        drag.setFrame(CGRect(x: 0, y: 0, width: 190, height: 240), of: "b")

        #expect(drag.target(lastID: "d", now: start + .seconds(1)) == nil)
    }

    @Test func belowTheLastCardIsTheEndOfTheBoard() {
        let drag = twoColumns()
        drag.pickUp("a", at: CGPoint(x: 30, y: 120))

        drag.move(to: CGPoint(x: 100, y: 700))

        #expect(drag.target(lastID: "d", now: start) == "d")
    }

    @Test func theHeldTagStaysUnderTheFingerWhileTheBoardScrolls() {
        let drag = twoColumns()
        drag.pickUp("a", at: CGPoint(x: 30, y: 120))
        let before = drag.center

        drag.gridOrigin = { CGPoint(x: 10, y: 40) }
        drag.gridMoved()

        #expect(drag.center == CGPoint(x: before.x, y: before.y + 60))
    }

    @Test func onlyTheEdgesScroll() {
        #expect(TagDrag.scrollSpeed(at: 450, in: 100...800) == 0)
        #expect(TagDrag.scrollSpeed(at: 100, in: 100...800) == -TagDrag.topSpeed)
        #expect(TagDrag.scrollSpeed(at: 800, in: 100...800) == TagDrag.topSpeed)
        #expect(TagDrag.scrollSpeed(at: 755, in: 100...800) == TagDrag.topSpeed / 2)
    }
}
