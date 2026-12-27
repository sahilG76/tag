import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

private func card(_ id: String) -> ProductCard {
    ProductCard(id: id, title: "Product \(id)", store: "Field Supply", price: "$68.00", image: nil, available: true)
}

private func page(_ ids: [String], total: Int? = nil, next: String? = nil) -> SearchPage {
    SearchPage(products: ids.map(card), total: total ?? ids.count, nextCursor: next)
}

private func isolatedDefaults() -> UserDefaults {
    let name = "SearchTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Holds a call open until the test releases it.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    /// Waits for ``open()`` even when the waiting task is cancelled, like a response already on its way.
    func wait() async {
        await Task.detached { [stream] in for await _ in stream { return } }.value
    }

    func open() {
        continuation.finish()
    }
}

/// Waits, yielding, until `condition` holds.
@MainActor
private func eventually(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() {
        await Task.yield()
    }
    #expect(condition())
}

@MainActor
private final class FakeSearch: SearchBackend {
    struct Call: Equatable {
        let query: String
        let filters: SearchFilters
        let cursor: String?
    }

    var results: (Call) async throws -> SearchPage = { _ in page([]) }
    var counts: (SearchFilters.Narrowing) async throws -> Int = { _ in 0 }
    var suggested: [String] = []
    private(set) var calls: [Call] = []
    private(set) var counted: [SearchFilters.Narrowing] = []

    func search(_ query: String, filters: SearchFilters, after cursor: String?) async throws -> SearchPage {
        let call = Call(query: query, filters: filters, cursor: cursor)
        calls.append(call)
        return try await results(call)
    }

    func count(_ query: String, narrowing: SearchFilters.Narrowing) async throws -> Int {
        counted.append(narrowing)
        return try await counts(narrowing)
    }

    func suggestions() async throws -> [String] { suggested }
}

private let under50 = SearchFilters(narrowing: .init(price: .preset(.under50)))
private let mens = SearchFilters(narrowing: .init(departments: [.men]))

@MainActor
@Suite struct SearchModelTests {
    @MainActor
    private final class Events {
        var all: [(AnalyticsEvent, [String: String])] = []
    }

    private let backend = FakeSearch()
    private let events = Events()

    private func makeModel() -> SearchModel {
        SearchModel(backend: backend, recents: RecentSearches(accountID: "a", defaults: isolatedDefaults())) { [events] event, properties in
            events.all.append((event, properties))
        }
    }

    private func ids(_ model: SearchModel) -> [String] { model.products.map(\.id) }

    @Test func searchesTheTextAsTypedAndRemembersIt() async {
        backend.results = { _ in page(["a"], total: 12) }
        let model = makeModel()

        model.text = "LINEN shrit "
        await model.submit()

        #expect(model.text == "LINEN shrit ")
        #expect(backend.calls.map(\.query) == ["LINEN shrit"])
        #expect(model.recents.queries == ["LINEN shrit"])
        #expect(model.phase == .loaded)
        #expect(model.total == 12)
    }

    @Test func blankTextDoesNotSearch() async {
        let model = makeModel()
        model.text = "   "
        await model.submit()

        #expect(backend.calls.isEmpty)
        #expect(model.phase == .start)
    }

    @Test func longTextIsCutToWhatTheAPITakes() {
        #expect(SearchModel.query(from: String(repeating: "a", count: 140))?.count == 100)
        #expect(SearchModel.query(from: String(repeating: "👜", count: 60))?.utf16.count == 100)
    }

    @Test func aLateAnswerForAnOldSearchIsDropped() async {
        let gate = Gate()
        backend.results = { call in
            guard call.query == "old" else { return page(["new"]) }
            await gate.wait()
            return page(["old"])
        }
        let model = makeModel()

        let old = Task { await model.submit("old") }
        await eventually { backend.calls.count == 1 }
        await model.submit("new")
        gate.open()
        await old.value

        #expect(model.query == "new")
        #expect(ids(model) == ["new"])
    }

    @Test func aLateFailureForOldFiltersIsDropped() async {
        let gate = Gate()
        backend.results = { call in
            guard call.filters == under50 else { return page(["a"]) }
            await gate.wait()
            throw Failed()
        }
        let model = makeModel()
        await model.submit("linen")

        let old = Task { await model.apply(under50) }
        await eventually { backend.calls.count == 2 }
        await model.apply(mens)
        gate.open()
        await old.value

        #expect(model.phase == .loaded)
        #expect(model.filters == mens)
    }

    @Test func clearingTheTextReturnsToTheStartAndDropsLateResults() async {
        let gate = Gate()
        backend.results = { _ in await gate.wait(); return page(["a"]) }
        let model = makeModel()

        let search = Task { await model.submit("linen") }
        await eventually { backend.calls.count == 1 }
        model.text = ""
        gate.open()
        await search.value

        #expect(model.phase == .start)
        #expect(model.products.isEmpty)
    }

    @Test func filtersPersistWhileTheQueryChanges() async {
        let model = makeModel()
        await model.submit("linen")
        await model.apply(under50)
        model.text = ""
        await model.submit("denim")

        #expect(backend.calls.last == .init(query: "denim", filters: under50, cursor: nil))
    }

    @Test func applyingTheSameFiltersDoesNotSearchAgain() async {
        let model = makeModel()
        await model.submit("linen")
        await model.apply(SearchFilters())

        #expect(backend.calls.count == 1)
    }

    @Test func pagesKeepTheQueryAndFiltersWithoutRepeats() async {
        backend.results = { call in
            call.cursor == nil ? page(["a", "b"], total: 3, next: "2") : page(["b", "c"], total: 3)
        }
        let model = makeModel()
        await model.submit("linen")
        model.text = "linen shi"
        await model.loadMore()

        #expect(ids(model) == ["a", "b", "c"])
        #expect(backend.calls.last == .init(query: "linen", filters: SearchFilters(), cursor: "2"))
        #expect(!model.hasMore)
    }

    @Test func aFailedSearchCanBeRetried() async {
        backend.results = { _ in throw Failed() }
        let model = makeModel()
        await model.submit("linen")
        #expect(model.phase == .failed)

        backend.results = { _ in page(["a"]) }
        await model.retry()
        #expect(ids(model) == ["a"])
    }

    @Test func analyticsNeverCarryTheSearchText() async {
        backend.results = { _ in page(["a"]) }
        let model = makeModel()
        await model.submit("secret gift")
        await model.apply(under50)

        #expect(events.all.map(\.0) == [.searchPerformed, .searchFilterApplied])
        #expect(!events.all.contains { $0.1.values.contains { $0.contains("secret") || $0.contains("Product") } })
    }

    @Test func suggestionsDropRepeats() async {
        backend.suggested = ["linen", "Minimal", "minimal"]
        let model = makeModel()
        await model.loadSuggestions()

        #expect(model.suggestions == ["linen", "Minimal"])
    }
}

@MainActor
@Suite struct RecentSearchesTests {
    @Test func keepsTheNewestFirstOncePerSearchPerAccount() {
        let defaults = isolatedDefaults()
        let recents = RecentSearches(accountID: "a", defaults: defaults)
        for index in 0..<10 { recents.add("search \(index)") }
        recents.add("SEARCH 5")

        #expect(recents.queries.count == RecentSearches.limit)
        #expect(recents.queries.first == "SEARCH 5")
        #expect(!recents.queries.contains("search 5"))
        #expect(RecentSearches(accountID: "a", defaults: defaults).queries == recents.queries)
        #expect(RecentSearches(accountID: "b", defaults: defaults).queries.isEmpty)
    }

    @Test func deletingAnAccountForgetsOnlyItsSearches() {
        let defaults = isolatedDefaults()
        let deleted = UUID()
        RecentSearches(accountID: deleted.uuidString.lowercased(), defaults: defaults).add("linen")
        RecentSearches(accountID: "b", defaults: defaults).add("denim")

        RecentSearches.forget(accountID: deleted.uuidString, defaults: defaults)

        #expect(RecentSearches(accountID: deleted.uuidString.lowercased(), defaults: defaults).queries.isEmpty)
        #expect(RecentSearches(accountID: "b", defaults: defaults).queries == ["denim"])
    }

    @Test func removesOneOrAll() {
        let recents = RecentSearches(accountID: "a", defaults: isolatedDefaults())
        recents.add("linen")
        recents.add("denim")
        recents.remove("linen")
        #expect(recents.queries == ["denim"])
        recents.clear()
        #expect(recents.queries.isEmpty)
    }
}

@MainActor
@Suite struct FilterCountTests {
    private let backend = FakeSearch()

    private func makeCount(known: (narrowing: SearchFilters.Narrowing, total: Int)? = nil) -> FilterCount {
        FilterCount(query: "linen", known: known, backend: backend, debounce: .zero)
    }

    @Test func showsACountOnlyForTheFiltersItCounted() async {
        backend.counts = { narrowing in narrowing == under50.narrowing ? 1 : 1234 }
        let count = makeCount(known: (.init(), 40))
        #expect(count.buttonTitle(for: SearchFilters()) == "Show 40 results")
        #expect(count.buttonTitle(for: under50) == "Show results")

        await count.update(for: under50)
        #expect(count.buttonTitle(for: under50) == "Show 1 result")
        #expect(count.buttonTitle(for: mens) == "Show results")
        #expect(count.buttonTitle(for: SearchFilters()) == "Show 40 results")
    }

    @Test func aLateCountNeverShowsForNewerFilters() async {
        let gate = Gate()
        backend.counts = { narrowing in
            if narrowing == under50.narrowing { await gate.wait(); return 7 }
            return 3
        }
        let count = makeCount()

        let old = Task { await count.update(for: under50) }
        await eventually { backend.counted.count == 1 }
        await count.update(for: mens)
        gate.open()
        await old.value

        #expect(count.count(for: mens) == 3)
        #expect(count.count(for: under50) == 7)
    }

    @Test func sortDoesNotCountAgain() async {
        let count = makeCount(known: (.init(), 40))
        await count.update(for: SearchFilters(sort: .newest))

        #expect(backend.counted.isEmpty)
        #expect(count.count(for: SearchFilters(sort: .newest)) == 40)
    }
}

@Suite struct SearchFiltersTests {
    @Test func typedPricesMakeAnOrderedRange() {
        #expect(PriceFilter.range(minimum: "", maximum: "") == nil)
        #expect(PriceFilter.range(minimum: "50", maximum: "") == .range(min: 50, max: nil))
        #expect(PriceFilter.range(minimum: "100", maximum: "50") == .range(min: 50, max: 100))
        #expect(PriceFilter.digits("$1,200.") == "1200")
    }

    @Test func rangesAreSentInCents() {
        #expect(PriceQuery(.range(min: 50, max: nil)).min == 5000)
        #expect(PriceQuery(.preset(.over200)).preset == .over200)
    }

    @Test func chipTitlesShowTheirValues() {
        var filters = SearchFilters(sort: .newest)
        #expect(filters.departmentTitle == nil)
        filters.narrowing = .init(departments: [.women, .men], price: .range(min: nil, max: 80))
        #expect(filters.departmentTitle == "Men's +1")
        #expect(filters.colorTitle == nil)
        #expect(filters.narrowing.price?.title == "Up to $80")
        #expect(filters.activeCount == 3)
    }

    @Test func colorsNarrowAndTitleTheirChip() {
        var filters = SearchFilters()
        filters.narrowing.colors = [.white]
        #expect(filters.colorTitle == "White")
        filters.narrowing.colors.insert(.black)
        #expect(filters.colorTitle == "Black +1")
        #expect(filters.activeCount == 1)
        #expect(!filters.narrowing.isEmpty)
    }
}
