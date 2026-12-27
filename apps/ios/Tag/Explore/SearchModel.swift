import APIClient
import Foundation
import Observation

/// Explore's search: the text being typed, the search it last ran, its filters and its results.
///
/// A search runs when it is submitted or its filters change. Each one replaces the last, whose late answers are dropped.
/// Filters stay while the text is edited or cleared, and go away with the model when the viewer leaves search.
@MainActor
@Observable
final class SearchModel {
    /// What the screen shows.
    enum Phase: Equatable {
        /// Before searching: recent and suggested searches.
        case start
        case loading
        case loaded
        case failed
    }

    /// The longest search text the API takes, in UTF-16 units.
    static let queryLimit = 100

    /// The text in the search bar, exactly as typed. Emptying it returns to ``Phase/start``.
    var text = "" {
        didSet {
            if text.isEmpty, phase != .start { returnToStart() }
        }
    }
    private(set) var phase: Phase = .start
    /// The search the results are for.
    private(set) var query = ""
    private(set) var filters = SearchFilters()
    private(set) var products: [ProductCard] = []
    /// Matching products across all pages.
    private(set) var total = 0
    private(set) var hasMore = false
    /// Whether the last attempt to load another page failed.
    private(set) var loadMoreFailed = false
    private(set) var suggestions: [String] = []
    let recents: RecentSearches

    @ObservationIgnored private let backend: any SearchBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent, [String: String]) -> Void
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var moreTask: Task<Void, Never>?

    /// - Parameters:
    ///   - backend: The search API.
    ///   - recents: The account's recent searches.
    ///   - capture: Sends analytics events, which never include the search text.
    init(
        backend: any SearchBackend,
        recents: RecentSearches,
        capture: @escaping @MainActor (AnalyticsEvent, [String: String]) -> Void = { Analytics.capture($0, properties: $1) }
    ) {
        self.backend = backend
        self.recents = recents
        self.capture = capture
    }

    /// Loads the searches to try. Without them, only recent searches show.
    func loadSuggestions() async {
        guard suggestions.isEmpty, let loaded = try? await backend.suggestions() else { return }
        var seen = Set<String>()
        suggestions = loaded.filter { seen.insert($0.lowercased()).inserted }
    }

    /// Runs the text in the search bar and remembers it. Blank text does nothing.
    func submit() async {
        guard let query = Self.query(from: text) else { return }
        self.query = query
        recents.add(query)
        await run(submitted: true)
    }

    /// Runs a recent or suggested search.
    ///
    /// - Parameter query: The search, which also fills the search bar.
    func submit(_ query: String) async {
        text = query
        await submit()
    }

    /// Changes the filters and runs the search again with them.
    ///
    /// - Parameter filters: The new filters. The same ones again do nothing.
    func apply(_ filters: SearchFilters) async {
        guard filters != self.filters else { return }
        self.filters = filters
        capture(.searchFilterApplied, Self.properties(of: filters))
        guard phase != .start else { return }
        await run()
    }

    /// Runs the last search again after it failed.
    func retry() async {
        await run()
    }

    /// Loads the next page of results, if there is one. While a page is loading, waits for it.
    func loadMore() async {
        if let moreTask { return await moreTask.value }
        guard hasMore, phase == .loaded else { return }
        let task = Task { await fetchMore() }
        moreTask = task
        await task.value
    }

    /// The search a text runs: trimmed, and no longer than the API takes.
    ///
    /// - Parameter text: What was typed.
    /// - Returns: The search, or `nil` for blank text.
    static func query(from text: String) -> String? {
        var query = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while query.utf16.count > queryLimit { query = query.dropLast() }
        return query.isEmpty ? nil : String(query)
    }

    private func returnToStart() {
        abandon()
        query = ""
        phase = .start
    }

    private func abandon() {
        generation += 1
        searchTask?.cancel()
        searchTask = nil
        moreTask?.cancel()
        moreTask = nil
        products = []
        total = 0
        nextCursor = nil
        hasMore = false
        loadMoreFailed = false
    }

    private func run(submitted: Bool = false) async {
        abandon()
        phase = .loading
        let task = Task { await fetchFirst(submitted: submitted) }
        searchTask = task
        await task.value
    }

    private func fetchFirst(submitted: Bool) async {
        let current = generation
        do {
            let page = try await backend.search(query, filters: filters, after: nil)
            guard current == generation else { return }
            append(page)
            total = page.total
            phase = .loaded
            if submitted {
                capture(.searchPerformed, ["results": String(page.total)].merging(Self.properties(of: filters)) { first, _ in first })
            }
        } catch {
            guard current == generation else { return }
            phase = .failed
        }
    }

    private func fetchMore() async {
        let current = generation
        defer { if current == generation { moreTask = nil } }
        let shown = products.count
        loadMoreFailed = false
        do {
            repeat {
                let page = try await backend.search(query, filters: filters, after: nextCursor)
                guard current == generation else { return }
                append(page)
            } while products.count == shown && hasMore
        } catch {
            if current == generation { loadMoreFailed = true }
        }
    }

    private func append(_ page: SearchPage) {
        var known = Set(products.map(\.id))
        products += page.products.filter { known.insert($0.id).inserted }
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
    }

    private static func properties(of filters: SearchFilters) -> [String: String] {
        let price = switch filters.narrowing.price {
        case .preset(let preset): preset.rawValue
        case .range: "range"
        case nil: "any"
        }
        return [
            "sort": filters.sort.rawValue,
            "departments": String(filters.narrowing.departments.count),
            "colors": filters.narrowing.colors.isEmpty
                ? "any" : filters.narrowing.colors.map(\.rawValue).sorted().joined(separator: ","),
            "price": price,
        ]
    }
}
