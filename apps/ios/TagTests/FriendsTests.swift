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

private func friendCard(_ id: String, items: [FeedItem] = [item("t1")], at seconds: Double = 0) -> FeedCard {
    FeedCard(
        id: "friend:\(id)", friend: friend(id), sharedBoard: nil, caption: nil, items: items,
        activityAt: Date(timeIntervalSince1970: seconds), unread: true
    )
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
    var friendLists: [() async throws -> [Friend]] = []
    private(set) var friendsCalls = 0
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

    func friends() async throws -> [Friend] {
        friendsCalls += 1
        guard !friendLists.isEmpty else { return friendList }
        return try await friendLists.removeFirst()()
    }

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

    @Test func aCardsLineEmphasizesOnlyTheNames() {
        func emphasized(_ card: FeedCard) -> [String] {
            card.styledTitle.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
                .map { String(card.styledTitle[$0.range].characters) }
        }
        #expect(emphasized(friendCard("maya")) == ["Maya"])
        #expect(emphasized(boardCard("board", by: "maya")) == ["Maya", "board"])
        #expect(String(boardCard("board", by: "maya").styledTitle.characters) == "Maya just shared the board 'board'")
    }

    @Test(arguments: [(-5, "now"), (59, "now"), (60, "1m"), (3599, "59m"), (7200, "2h"), (86_400, "1d"), (86_400 * 21, "3w")])
    func ageIsShort(seconds: Double, expected: String) {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        #expect(FeedCard.age(of: now.addingTimeInterval(-seconds), now: now) == expected)
    }

    @Test func tagDetailSaysWhereAProductIsFrom() {
        #expect(FriendContext(friend: friend("maya"), board: FriendBoardName(id: "b", name: "Weekend market")).label == "From Maya's “Weekend market”")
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

    @Test func anEmptyFeedWithFriendsSaysNothingIsSharedYet() async {
        backend.feeds = [{ page([], hasFriends: true) }, { page([], hasFriends: false) }, { page([friendCard("a")]) }]
        let model = FriendsFeedModel(backend: backend)
        #expect(model.emptyFeed == nil)

        await model.refresh()
        #expect(model.emptyFeed == .nothingShared)
        #expect(model.emptyFeed?.title == "Nothing shared with you yet")
        #expect(model.emptyFeed?.message.contains("start private") == true)

        await model.refresh()
        #expect(model.emptyFeed == .noFriends)

        await model.refresh()
        #expect(model.emptyFeed == nil)
    }

    /// Loads a and b, then c, with the reader scrolled down.
    private func scrolledModel() async -> FriendsFeedModel {
        backend.feeds = [
            { page([friendCard("a", at: 90), friendCard("b", at: 80)], next: "c1", asOf: 100) },
            { page([friendCard("c", at: 70)], next: "c2") },
        ]
        let model = FriendsFeedModel(backend: backend)
        await model.refresh()
        await model.loadMore()
        model.setAtTop(false)
        return model
    }

    @Test func aQuietRefreshKeepsLoadedPagesAndHoldsNewerCardsUntilTheTop() async {
        let model = await scrolledModel()
        backend.feeds = [
            { page([friendCard("new", at: 99), friendCard("b", items: [item("t9")], at: 98)], next: "d1", asOf: 200) },
            { page([friendCard("a", at: 90), friendCard("c", at: 70)], next: "d2") },
            { page([friendCard("d", at: 60)], next: "d3") },
            { page([friendCard("e", at: 50)]) },
        ]
        let before = model.pageID

        await model.refresh(quietly: true)
        #expect(ids(model) == ["friend:a", "friend:b", "friend:c", "friend:d"])
        #expect(model.cards[1].items.map(\.id) == ["t9"])
        #expect(model.asOf == Date(timeIntervalSince1970: 100))
        #expect(model.pageID != before)

        await model.loadMore()
        #expect(ids(model) == ["friend:a", "friend:b", "friend:c", "friend:d", "friend:e"])

        model.setAtTop(true)
        #expect(ids(model) == ["friend:new", "friend:b", "friend:a", "friend:c", "friend:d", "friend:e"])
        #expect(model.asOf == Date(timeIntervalSince1970: 200))
    }

    @Test func aQuietRefreshDropsWhatIsGoneWhileTheReaderIsDown() async {
        let model = await scrolledModel()
        backend.feeds = [{ page([friendCard("a", at: 90), friendCard("c", at: 70)]) }]
        await model.refresh(quietly: true)
        #expect(ids(model) == ["friend:a", "friend:c"])
        #expect(!model.hasMore)
    }

    @Test func aQuietRefreshThatFailsPartwayChangesNothing() async {
        let model = await scrolledModel()
        backend.feeds = [{ page([friendCard("new", at: 99)], next: "d1") }]
        await model.refresh(quietly: true)
        model.setAtTop(true)
        #expect(ids(model) == ["friend:a", "friend:b", "friend:c"])
        #expect(model.toast == nil)
    }

    @Test func aForgottenFriendIsNotWaitingAtTheTopEither() async {
        let model = await scrolledModel()
        backend.feeds = [{ page([friendCard("new", at: 99), friendCard("a", at: 90)]) }]
        await model.refresh(quietly: true)
        await model.forget(friendID: "new")
        model.setAtTop(true)
        #expect(ids(model) == ["friend:a"])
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
        await model.markSeen(asOf: nil)
        await model.refresh()
        await model.markSeen(asOf: nil)
        await model.markSeen(asOf: model.asOf)
        await model.markSeen(asOf: model.asOf)
        await model.refresh()
        backend.seenFails = true
        await model.markSeen(asOf: model.asOf)
        backend.seenFails = false
        await model.markSeen(asOf: model.asOf)

        #expect(backend.seen.map(\.timeIntervalSince1970) == [100, 200, 200])
    }
}

@MainActor
@Suite struct FriendsListModelTests {
    private let backend = FakeFriends()
    private let people = [
        friend("1", username: "ana.r", name: "Ana Ruiz"), friend("2", username: "bencole", name: "Ben Cole"),
        friend("3", username: "zoe", name: "Zoé Bell"),
    ]

    private func loaded(_ friends: [Friend]) async -> FriendsListModel {
        backend.friendList = friends
        let model = FriendsListModel(backend: backend)
        await model.load()
        return model
    }

    @Test func theTitleCountsFriends() async {
        #expect(await loaded([]).title == "Friends")
        #expect(await loaded([people[0]]).title == "1 friend")
        #expect(await loaded(people).title == "3 friends")
    }

    @Test(arguments: [
        ("", ["1", "2", "3"]), ("  ", ["1", "2", "3"]), ("ben", ["2"]), ("COLE", ["2"]), ("@ana", ["1"]), (" zoe b", ["3"]),
        ("be", ["2", "3"]), ("zed", []),
    ])
    func searchFindsNamesAndUsernames(text: String, expected: [String]) async {
        #expect(await loaded(people).matching(text).map(\.id) == expected)
    }

    @Test func unfriendingTakesThemOutEvenOfflineAndOfAnOlderAnswer() async {
        let model = await loaded(people)
        let gate = Gate()
        let everyone = people
        backend.friendLists = [{ await gate.wait(); return everyone }, { throw Failed() }]
        let older = Task { await model.load() }
        await eventually { backend.friendsCalls == 2 }

        await model.forget(friendID: "2")
        gate.open()
        await older.value

        #expect(model.friends.map(\.id) == ["1", "3"])
        #expect(model.title == "2 friends")
        #expect(model.toast == nil)
    }

    @Test func aFailedRefreshKeepsTheListAndSaysSoOnlyWhenAsked() async {
        let model = await loaded(people)
        backend.friendLists = [{ throw Failed() }, { throw Failed() }]
        await model.load(quietly: true)
        #expect(model.toast == nil)
        await model.load()
        #expect(model.toast != nil)
        #expect(model.phase == .loaded)
        #expect(model.friends.count == 3)
    }

    @Test func aFailedFirstLoadCanBeRetried() async {
        backend.friendLists = [{ throw Failed() }]
        backend.friendList = people
        let model = FriendsListModel(backend: backend)
        await model.load(quietly: true)
        #expect(model.phase == .failed)
        await model.load()
        #expect(model.phase == .loaded)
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

        await model.load()
        #expect(model.phase == .notAvailable)
        #expect(model.friend == Friend(id: "1", username: "", name: "", photoKey: nil, pronouns: nil))

        backend.friendList = [maya]
        backend.profiles = [{ FriendProfile(friend: maya, boards: []) }]
        await model.load()
        #expect(model.phase == .loaded)
        #expect(model.friend == maya)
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

        await model.load()
        #expect(model.phase == .notAvailable)
        #expect(model.name.isEmpty)

        backend.boards = [{ contents(["a"]) }]
        await model.load()
        #expect(model.phase == .loaded)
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
