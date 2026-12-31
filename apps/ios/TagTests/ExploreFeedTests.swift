import Foundation
import SwiftUI
import Testing
import UIKit

@testable import Tag
import enum Tag.GridLayout

private struct Failed: Error {}

private func card(_ id: String) -> ProductCard {
    ProductCard(id: id, title: "Product \(id)", store: "Field Supply", price: "$68.00", image: nil, available: true)
}

private func page(_ request: String, _ ids: [String], next: String? = nil) -> ExplorePage {
    ExplorePage(requestID: request, products: ids.map(card), nextCursor: next)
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

/// Checks `condition` up to 2,000 times, 5 ms apart, until it holds. Counting checks rather than time keeps a stalled
/// main thread from using up the wait.
@MainActor
private func eventually(_ condition: () -> Bool) async {
    var checks = 0
    while !condition(), checks < 2000 {
        try? await Task.sleep(for: .milliseconds(5))
        checks += 1
    }
    #expect(condition())
}

/// Answers each page call with the next queued handler and records its cursor.
@MainActor
private final class FakeExplore: ExploreBackend {
    var answers: [() async throws -> ExplorePage] = []
    private(set) var cursors: [String?] = []

    func page(after cursor: String?) async throws -> ExplorePage {
        cursors.append(cursor)
        guard !answers.isEmpty else { throw Failed() }
        return try await answers.removeFirst()()
    }

    func recordViewed(_ productIDs: [String], requestID: String) async throws {}
}

@MainActor
@Suite struct ExploreFeedModelTests {
    private let backend = FakeExplore()

    private func ids(_ model: ExploreFeedModel) -> [String] { model.products.map(\.id) }

    @Test func pagesThroughOneRankingWithoutRepeats() async {
        backend.answers = [{ page("r1", ["a", "b"], next: "c1") }, { page("r1", ["b", "c"]) }]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        await model.loadMore()
        await model.loadMore()

        #expect(ids(model) == ["a", "b", "c"])
        #expect(backend.cursors == [nil, "c1"])
        #expect(!model.hasMore)
    }

    @Test func refreshRanksAgainAndReplacesTheFeed() async {
        backend.answers = [{ page("r1", ["a", "b"], next: "c1") }, { page("r2", ["c", "a"]) }]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        await model.refresh()

        #expect(ids(model) == ["c", "a"])
        #expect(model.requestID(for: "a") == "r2")
        #expect(backend.cursors == [nil, nil])
    }

    @Test func failedRefreshKeepsTheFeedAndItsNextPage() async {
        backend.answers = [{ page("r1", ["a"], next: "c1") }, { throw Failed() }, { page("r1", ["b"]) }]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        await model.refresh()

        #expect(model.phase == .loaded)
        #expect(ids(model) == ["a"])
        #expect(model.toast?.message == ExploreFeedModel.refreshFailedMessage)

        await model.loadMore()
        #expect(ids(model) == ["a", "b"])
    }

    @Test func failedFirstLoadCanBeRetried() async {
        backend.answers = [{ throw Failed() }, { page("r1", ["a"]) }]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        #expect(model.phase == .failed)
        #expect(model.toast == nil)

        await model.refresh()
        #expect(model.phase == .loaded)
    }

    @Test func expiredRankingMidScrollKeepsWhatIsShownAndAddsOnlyNewProducts() async {
        backend.answers = [
            { page("r1", ["a", "b"], next: "c1") },
            { throw ExploreError.feedExpired },
            { page("r2", ["b", "a"], next: "c2") },
            { page("r2", ["a", "c"], next: "c3") },
        ]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        await model.loadMore()

        #expect(ids(model) == ["a", "b", "c"])
        #expect(model.requestID(for: "a") == "r1")
        #expect(model.requestID(for: "c") == "r2")
        #expect(backend.cursors == [nil, "c1", nil, "c2"])
        #expect(model.hasMore)
        #expect(!model.loadMoreFailed)
    }

    @Test func viewedCardsAreLoggedBeforeEveryNewRanking() async {
        backend.answers = [
            { page("r1", ["a"], next: "c1") },
            { page("r2", ["a"], next: "c2") },
            { throw ExploreError.feedExpired },
            { page("r3", ["b"]) },
        ]
        var pagesAskedBefore: [Int] = []
        let model = ExploreFeedModel(backend: backend) { [backend] in pagesAskedBefore.append(backend.cursors.count) }

        await model.loadIfNeeded()
        await model.refresh()
        await model.loadMore()

        #expect(pagesAskedBefore == [0, 1, 3])
        #expect(backend.cursors == [nil, nil, "c2", nil])
        #expect(ids(model) == ["a", "b"])
    }

    @Test func failedPageKeepsTheFeedAndRetries() async {
        backend.answers = [{ page("r1", ["a"], next: "c1") }, { throw Failed() }, { page("r1", ["b"]) }]
        let model = ExploreFeedModel(backend: backend)

        await model.loadIfNeeded()
        await model.loadMore()
        #expect(model.loadMoreFailed)
        #expect(ids(model) == ["a"])

        await model.loadMore()
        #expect(!model.loadMoreFailed)
        #expect(ids(model) == ["a", "b"])
    }

    @Test func pageFromBeforeARefreshIsDroppedAndTheNewFeedStillPages() async {
        let gate = Gate()
        backend.answers = [
            { page("r1", ["a"], next: "c1") },
            { await gate.wait(); return page("r1", ["old"]) },
            { page("r2", ["n"], next: "c2") },
            { page("r2", ["m"]) },
        ]
        let model = ExploreFeedModel(backend: backend)
        await model.loadIfNeeded()

        let stale = Task { await model.loadMore() }
        await eventually { backend.cursors.count == 2 }
        await model.refresh()
        await model.loadMore()
        gate.open()
        await stale.value

        #expect(ids(model) == ["n", "m"])
    }

    @Test func onlyTheLatestOverlappingRefreshCounts() async {
        let gate = Gate()
        backend.answers = [{ await gate.wait(); return page("r1", ["old"]) }, { page("r2", ["new"]) }]
        let model = ExploreFeedModel(backend: backend)

        let first = Task { await model.refresh() }
        await eventually { backend.cursors.count == 1 }
        await model.refresh()
        gate.open()
        await first.value

        #expect(ids(model) == ["new"])
    }
}

@MainActor
@Suite struct ViewedCardsTests {
    /// Records batches, failing while `fails` is set.
    @MainActor
    private final class Log {
        var batches: [(request: String, ids: [String])] = []
        var fails = false
        var events: [[String: Int]] = []
    }

    private let log = Log()

    private func makeCards(delay: Duration = .seconds(60)) -> ViewedCards {
        ViewedCards(delay: delay, send: { [log] ids, request in
            try await Task.sleep(for: .milliseconds(5))
            if log.fails { throw Failed() }
            log.batches.append((request, ids))
        }, capture: { [log] _, properties in log.events.append(properties) })
    }

    @Test func sendsEachCardOncePerRankingGroupedByRanking() async {
        let cards = makeCards()
        cards.record("a", requestID: "r1")
        cards.record("a", requestID: "r1")
        cards.record("a", requestID: "r2")
        cards.record("b", requestID: "r1")
        await cards.flush()
        cards.record("b", requestID: "r1")
        await cards.flush()

        #expect(log.batches.map(\.request) == ["r1", "r2"])
        #expect(log.batches.map(\.ids) == [["a", "b"], ["a"]])
        #expect(log.events == [["count": 2], ["count": 1]])
    }

    @Test func aFullBatchIsSentWithoutWaiting() async {
        let cards = makeCards()
        for index in 0..<ViewedCards.batchSize { cards.record("\(index)", requestID: "r1") }

        await eventually { log.batches.count == 1 }
        #expect(log.batches.first?.ids.count == ViewedCards.batchSize)
    }

    @Test func aSmallBatchIsSentOnceTheDelayPasses() async {
        let cards = makeCards(delay: .milliseconds(10))
        cards.record("a", requestID: "r1")
        await eventually { log.batches.count == 1 }
        cards.record("b", requestID: "r1")
        await eventually { log.batches.count == 2 }

        #expect(log.batches.map(\.ids) == [["a"], ["b"]])
    }

    @Test func flushingWaitsForABatchAlreadyOnItsWay() async {
        let cards = makeCards()
        cards.record("a", requestID: "r1")
        let first = Task { await cards.flush() }
        await Task.yield()
        cards.record("b", requestID: "r1")
        await cards.flush()

        #expect(log.batches.flatMap(\.ids) == ["a", "b"])
        await first.value
    }

    @Test func cancellingTheCallerStillSendsTheBatch() async {
        let cards = makeCards()
        cards.record("a", requestID: "r1")
        let caller = Task { await cards.flush() }
        caller.cancel()
        await caller.value

        #expect(log.batches.map(\.ids) == [["a"]])
    }

    @Test func aFailedBatchIsSentAgainLater() async {
        let cards = makeCards()
        log.fails = true
        cards.record("a", requestID: "r1")
        await cards.flush()
        log.fails = false
        cards.record("b", requestID: "r1")
        await cards.flush()

        #expect(log.batches.map(\.ids) == [["a", "b"]])
    }
}

@MainActor
@Suite struct ProductResultsGridTests {
    /// The feed on screen and what its grid reported.
    @MainActor
    @Observable
    final class Feed {
        var ranking = "r1"
        var layout = GridLayout.default
        var products = [card("a"), card("b")]
        var hidden: Set<String> = []
        @ObservationIgnored var views: [String] = []
    }

    private struct Screen: View {
        let feed: Feed

        var body: some View {
            ProductResultsGrid(
                products: feed.products,
                hidden: feed.hidden,
                layout: feed.layout,
                source: .explore,
                hasMore: false,
                loadMoreFailed: false,
                loadMore: {},
                ranking: { _ in feed.ranking },
                viewed: { feed.views.append("\($1)-\($0)") }
            ) {
                EmptyView()
            }
        }
    }

    private func show(_ feed: Feed) throws -> UIWindow {
        let api = APIStore()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: Screen(feed: feed).environment(api).environment(TagStore.live(api: api, accountID: nil))
        )
        window.isHidden = false
        return window
    }

    @Test func aHiddenCardLeavesTheGridAndComesBack() async throws {
        let feed = Feed()
        let window = try show(feed)
        defer { window.isHidden = true }
        await eventually { feed.views.sorted() == ["r1-a", "r1-b"] }

        feed.hidden = ["a"]
        feed.ranking = "r2"
        await eventually { feed.views.contains("r2-b") }
        #expect(!feed.views.contains("r2-a"))

        feed.hidden = []
        await eventually { feed.views.contains("r2-a") }
    }

    @Test func cardsStillOnScreenCountAgainInANewRanking() async throws {
        let feed = Feed()
        let window = try show(feed)
        defer { window.isHidden = true }
        await eventually { feed.views.sorted() == ["r1-a", "r1-b"] }

        feed.ranking = "r2"
        feed.products = [card("c"), card("a")] + (0..<40).map { card("new\($0)") } + [card("b")]
        await eventually { feed.views.contains("r2-a") }
        #expect(!feed.views.contains("r2-b"))
    }

    @Test func aNewLayoutCountsOnlyCardsItLeavesOnScreen() async throws {
        let feed = Feed()
        feed.products = (0..<60).map { card("\($0)") }
        let window = try show(feed)
        defer { window.isHidden = true }
        await eventually { feed.views.contains("r1-0") }

        feed.layout = .compact
        await eventually { feed.views.contains("r1-8") }
        #expect(!feed.views.contains("r1-59"))
    }
}

@MainActor
@Suite struct GridPlaceTests {
    private let place = GridPlace()

    private func cards(_ layout: GridLayout) -> [GridPlace.Card] {
        ["a", "b", "c", "d"].map { GridPlace.Card(productID: $0, layout: layout, ranking: "r1") }
    }

    @Test func holdsTheFirstCardOnScreenUntilTheViewerScrolls() {
        _ = place.set(cards(.default)[2], visible: true)
        _ = place.set(cards(.default)[1], visible: true)
        #expect(place.hold(in: cards(.default)) == "b")

        _ = place.set(cards(.compact)[0], visible: true)
        #expect(place.hold(in: cards(.compact)) == "b")

        place.release()
        _ = place.set(cards(.wide)[3], visible: true)
        #expect(place.hold(in: cards(.wide)) == "d")
    }

    @Test func staysAtTheTopWhenTheFirstCardIsOnScreen() {
        _ = place.set(cards(.default)[0], visible: true)
        #expect(place.hold(in: cards(.default)) == nil)
    }

    @Test func cardsPassingByWhileALayoutSettlesDontCount() {
        #expect(place.settle(.default, cards: cards(.default)).isEmpty)
        #expect(place.set(cards(.default)[0], visible: true))

        #expect(!place.set(cards(.compact)[1], visible: true))
        #expect(!place.set(cards(.compact)[2], visible: true))
        #expect(!place.set(cards(.compact)[1], visible: false))
        #expect(place.settle(.compact, cards: cards(.compact)).map(\.productID) == ["c"])
        #expect(place.set(cards(.compact)[3], visible: true))
    }
}
