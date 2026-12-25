import APIClient
import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

private func friend(_ id: String, username: String? = nil, name: String = "Maya Chen", pronouns: String? = nil) -> Friend {
    Friend(id: id, username: username ?? id, name: name, photoKey: nil, pronouns: pronouns)
}

private func item(_ id: String, board: String = "b1") -> FeedItem {
    let product = ProductCard(id: "p-\(id)", title: "Product \(id)", store: "Field Supply", price: nil, image: nil, available: true)
    return FeedItem(id: id, product: product, board: FriendBoardName(id: board, name: "Board \(board)"))
}

private func friendCard(_ id: String, items: [FeedItem] = [item("t1")]) -> FeedCard {
    FeedCard(id: "friend:\(id)", friend: friend(id), sharedBoard: nil, caption: nil, items: items, activityAt: .now, unread: true)
}

private func boardCard(_ board: String, by id: String) -> FeedCard {
    FeedCard(
        id: "board:\(board)", friend: friend(id), sharedBoard: FriendBoardName(id: board, name: board),
        caption: "Maya just shared the board '\(board)'", items: [item("t-\(board)", board: board)], activityAt: .now, unread: true
    )
}

private func page(_ cards: [FeedCard], next: String? = nil, hasFriends: Bool = true, asOf: Double = 0) -> FeedPage {
    FeedPage(cards: cards, hasFriends: hasFriends, asOf: Date(timeIntervalSince1970: asOf), nextCursor: next)
}

private func boardSummary(_ id: String) -> BoardSummary {
    BoardSummary(id: id, name: "Board \(id)", visibility: .friends, tagCount: 1, cover: [])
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
        continuation.finish()
    }
}

/// Waits up to 10 seconds until `condition` holds.
@MainActor
private func eventually(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition())
}

/// Answers each call with the next queued handler and records what was asked.
@MainActor
private final class FakeFriends: FriendsBackend {
    var feeds: [() async throws -> FeedPage] = []
    var profiles: [() async throws -> FriendProfile] = []
    var boards: [() async throws -> BoardContents] = []
    var friendList: [Friend] = []
    var seenFails = false
    var unfriendFails = false
    private(set) var cursors: [String?] = []
    private(set) var seen: [Date] = []
    private(set) var usernames: [String] = []
    private(set) var unfriended: [String] = []

    func feed(after cursor: String?) async throws -> FeedPage {
        cursors.append(cursor)
        guard !feeds.isEmpty else { throw Failed() }
        return try await feeds.removeFirst()()
    }

    func markFeedSeen(asOf: Date) async throws {
        seen.append(asOf)
        if seenFails { throw Failed() }
    }

    func friends() async throws -> [Friend] { friendList }

    func profile(username: String) async throws -> FriendProfile {
        usernames.append(username)
        guard !profiles.isEmpty else { throw Failed() }
        return try await profiles.removeFirst()()
    }

    func unfriend(userID: String) async throws {
        if unfriendFails { throw Failed() }
        unfriended.append(userID)
    }

    func board(_ boardID: String) async throws -> BoardContents {
        guard !boards.isEmpty else { throw Failed() }
        return try await boards.removeFirst()()
    }
}

@Suite struct FeedCardTests {
    @Test func aFriendsCardNamesWhoseTagsTheyAre() {
        #expect(friendCard("maya").title == "Maya's latest Tag")
        #expect(friendCard("maya", items: [item("a"), item("b")]).title == "Maya's latest Tags")
        #expect(boardCard("Studio", by: "maya").title == "Maya just shared the board 'Studio'")
    }

    @Test(arguments: [(-5, "now"), (59, "now"), (60, "1m"), (3599, "59m"), (7200, "2h"), (86_400, "1d"), (86_400 * 21, "3w")])
    func ageIsShort(seconds: Double, expected: String) {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        #expect(FeedCard.age(of: now.addingTimeInterval(-seconds), now: now) == expected)
    }

    @Test func tagDetailSaysWhereAProductIsFrom() {
        #expect(FriendContext(friend: friend("maya"), boardName: "Weekend market").label == "From Maya's “Weekend market”")
    }

    @Test func decodesACardWithoutABoard() throws {
        let json = """
        {"id":"friend:1","kind":"friend","board":null,"caption":null,"activityAt":"2026-12-25T10:00:00Z","unread":true,"items":[],
        "friend":{"id":"1","username":"maya","name":"Maya Chen","photoKey":null,"pronouns":"she/her"}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let card = FeedCard(try decoder.decode(Components.Schemas.FeedCard.self, from: Data(json.utf8)))
        #expect(card.sharedBoard == nil)
        #expect(card.friend == friend("1", username: "maya", pronouns: "she/her"))
    }
}

@MainActor
@Suite struct FriendsFeedModelTests {
    private let backend = FakeFriends()

    private func ids(_ model: FriendsFeedModel) -> [String] { model.cards.map(\.id) }

    @Test func pagesWithoutRepeatingACard() async {
        backend.feeds = [
            { page([friendCard("a"), friendCard("b")], next: "c1") },
            { page([friendCard("b")], next: "c2") },
            { page([friendCard("c")]) },
        ]
        let model = FriendsFeedModel(backend: backend)

        await model.refresh()
        await model.loadMore()
        await model.loadMore()

        #expect(ids(model) == ["friend:a", "friend:b", "friend:c"])
        #expect(backend.cursors == [nil, "c1", "c2"])
        #expect(!model.hasMore)
    }

    @Test func aPageThatArrivesAfterARefreshIsDropped() async {
        let gate = Gate()
        backend.feeds = [
            { page([friendCard("a")], next: "c1") },
            { await gate.wait(); return page([friendCard("old")]) },
            { page([friendCard("new")]) },
        ]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()
        let more = Task { await model.loadMore() }
        await eventually { backend.cursors.count == 2 }

        await model.refresh()
        gate.open()
        await more.value

        #expect(ids(model) == ["friend:new"])
    }

    @Test func onlyTheLatestOfOverlappingRefreshesCounts() async {
        let gate = Gate()
        backend.feeds = [{ await gate.wait(); return page([friendCard("old")]) }, { page([friendCard("new")]) }]
        let model = FriendsFeedModel(backend: backend)
        let first = Task { await model.refresh() }
        await eventually { backend.cursors.count == 1 }

        await model.refresh()
        gate.open()
        await first.value

        #expect(ids(model) == ["friend:new"])
    }

    @Test func aFailedRefreshKeepsTheFeedAndSaysSoOnlyWhenAsked() async {
        backend.feeds = [{ page([friendCard("a")]) }]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()

        await model.refresh(quietly: true)
        #expect(model.toast == nil)

        await model.refresh()
        #expect(model.toast?.message == FriendsFeedModel.refreshFailedMessage)
        #expect(ids(model) == ["friend:a"])
        #expect(model.phase == .loaded)
    }

    @Test func aFailedFirstLoadCanBeRetried() async {
        backend.feeds = [{ throw Failed() }, { page([], hasFriends: false) }]
        let model = FriendsFeedModel(backend: backend)

        await model.refresh(quietly: true)
        #expect(model.phase == .failed)

        await model.refresh()
        #expect(model.phase == .loaded)
        #expect(!model.hasFriends)
    }

    @Test func forgettingAFriendTakesEveryCardOfTheirsOutEvenOffline() async {
        backend.feeds = [{ page([friendCard("a"), boardCard("x", by: "a"), friendCard("b")]) }]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()

        await model.forget(friendID: "a")

        #expect(ids(model) == ["friend:b"])
        #expect(model.toast == nil)
    }

    @Test func aRefreshStartedBeforeForgettingAFriendNeverBringsThemBack() async {
        let gate = Gate()
        backend.feeds = [
            { page([friendCard("a")]) },
            { await gate.wait(); return page([friendCard("a")]) },
            { page([], hasFriends: false) },
        ]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()
        let refresh = Task { await model.refresh() }
        await eventually { backend.cursors.count == 2 }

        await model.forget(friendID: "a")
        gate.open()
        await refresh.value

        #expect(model.cards.isEmpty)
        #expect(!model.hasFriends)
    }

    @Test func forgettingABoardTakesItsCardAndTagsOut() async {
        let mixed = friendCard("a", items: [item("1", board: "x"), item("2", board: "y")])
        backend.feeds = [{ page([boardCard("x", by: "a"), mixed, friendCard("b", items: [item("3", board: "x")])]) }]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()

        await model.forget(boardID: "x")

        #expect(ids(model) == ["friend:a"])
        #expect(model.cards.first?.items.map(\.id) == ["2"])
    }

    @Test func marksEachRefreshSeenOnceWithItsOwnTime() async {
        backend.feeds = [{ page([], asOf: 100) }, { page([], asOf: 200) }]
        let model = FriendsFeedModel(backend: backend)
        await model.markSeen()
        await model.refresh()
        await model.markSeen()
        await model.markSeen()
        await model.refresh()
        backend.seenFails = true
        await model.markSeen()
        backend.seenFails = false
        await model.markSeen()

        #expect(backend.seen.map(\.timeIntervalSince1970) == [100, 200, 200])
    }
}

@MainActor
@Suite struct FriendProfileModelTests {
    private let backend = FakeFriends()
    private let maya = friend("1", username: "maya", pronouns: "she/her")

    @Test func countsOnlyTheBoardsOnScreen() async {
        backend.profiles = [{ FriendProfile(friend: maya, boards: [boardSummary("a")]) }]
        let model = FriendProfileModel(friend: maya, backend: backend)
        #expect(model.subtitle == "@maya · she/her")

        await model.load()
        #expect(model.subtitle == "@maya · she/her · 1 board")
    }

    @Test func someoneWhoIsNoLongerAFriendIsNotAvailable() async {
        backend.profiles = [
            { FriendProfile(friend: maya, boards: [boardSummary("a")]) },
            { throw FriendsError.notAvailable },
        ]
        let model = FriendProfileModel(friend: maya, backend: backend)
        await model.load()
        await model.load()

        #expect(model.phase == .notAvailable)
        #expect(model.boards.isEmpty)
    }

    @Test func aFriendWhoChangedUsernameStillOpens() async {
        let renamed = friend("1", username: "maya.c")
        backend.friendList = [renamed]
        backend.profiles = [
            { FriendProfile(friend: friend("2", username: "maya"), boards: []) },
            { FriendProfile(friend: renamed, boards: [boardSummary("a")]) },
        ]
        let model = FriendProfileModel(friend: maya, backend: backend)
        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.friend == renamed)
        #expect(backend.usernames == ["maya", "maya.c"])
    }

    @Test func aFailedRefreshKeepsTheProfile() async {
        backend.profiles = [{ FriendProfile(friend: maya, boards: [boardSummary("a")]) }]
        let model = FriendProfileModel(friend: maya, backend: backend)
        await model.load()
        await model.load()

        #expect(model.phase == .loaded)
        #expect(model.boards.count == 1)
    }

    @Test func aLoadStillOutWhenUnfriendingNeverShowsTheProfileAgain() async {
        let gate = Gate()
        backend.profiles = [{ await gate.wait(); return FriendProfile(friend: maya, boards: [boardSummary("a")]) }]
        let model = FriendProfileModel(friend: maya, backend: backend)
        let load = Task { await model.load() }
        await eventually { backend.usernames.count == 1 }

        #expect(await model.unfriend())
        gate.open()
        await load.value

        #expect(model.phase == .notAvailable)
        #expect(backend.unfriended == ["1"])
    }

    @Test func aFailedUnfriendKeepsTheProfile() async {
        backend.profiles = [{ FriendProfile(friend: maya, boards: []) }]
        backend.unfriendFails = true
        let model = FriendProfileModel(friend: maya, backend: backend)
        await model.load()

        #expect(await !model.unfriend())
        #expect(model.phase == .loaded)
        #expect(model.toast?.message == "Couldn't unfriend Maya — try again")
    }
}

@MainActor
@Suite struct FriendBoardModelTests {
    private let backend = FakeFriends()

    private func contents(_ ids: [String]) -> BoardContents {
        BoardContents(board: boardSummary("x"), items: ids.map { BoardItem(id: $0, product: item($0).product) })
    }

    @Test func aBoardMadePrivateWhileOpenLeavesNothingBehind() async {
        backend.boards = [{ contents(["a", "b"]) }, { throw FriendsError.notAvailable }]
        let model = FriendBoardModel(board: FriendBoardName(id: "x", name: "Old name"), backend: backend)
        await model.load()
        #expect(model.name == "Board x")
        #expect(model.countLabel == "2 Tags")

        await model.load()
        #expect(model.phase == .notAvailable)
        #expect(model.products.isEmpty)
    }

    @Test func aFailedRefreshKeepsTheBoardAndAFailedFirstLoadCanBeRetried() async {
        backend.boards = [{ throw Failed() }, { contents(["a"]) }, { throw Failed() }]
        let model = FriendBoardModel(board: FriendBoardName(id: "x", name: "x"), backend: backend)
        await model.load()
        #expect(model.phase == .failed)
        await model.load()
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.products.count == 1)
    }

    @Test func aLateAnswerNeverReplacesANewerOne() async {
        let gate = Gate()
        backend.boards = [{ await gate.wait(); return contents(["old"]) }, { throw FriendsError.notAvailable }]
        let model = FriendBoardModel(board: FriendBoardName(id: "x", name: "x"), backend: backend)
        let first = Task { await model.load() }
        await eventually { backend.boards.count == 1 }
        await model.load()
        gate.open()
        await first.value
        #expect(model.phase == .notAvailable)
        #expect(model.products.isEmpty)
    }
}
