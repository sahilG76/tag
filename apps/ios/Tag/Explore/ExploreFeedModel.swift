import APIClient
import Foundation
import Observation

/// The ranked Explore feed, loaded a page at a time from one ranking.
///
/// A refresh ranks again and swaps the feed in whole, only once it succeeds. When the ranking expires mid-scroll, the
/// feed continues from a new one: products already showing stay where they are and only new ones are added below.
@MainActor
@Observable
final class ExploreFeedModel {
    /// Where the feed is in loading its first page.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// The toast after a failed refresh of a feed that stays on screen.
    static let refreshFailedMessage = "Couldn't refresh Explore — try again"

    private(set) var phase: Phase = .loading
    private(set) var products: [ProductCard] = []
    /// Whether more pages are left to load.
    private(set) var hasMore = false
    /// Whether the last attempt to load another page failed.
    private(set) var loadMoreFailed = false
    /// The latest failed refresh's toast.
    private(set) var toast: TagStore.Toast?

    @ObservationIgnored private let backend: any ExploreBackend
    @ObservationIgnored private let beforeRanking: () async -> Void
    @ObservationIgnored private var requestIDs: [String: String] = [:]
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    @ObservationIgnored private var refreshes = 0
    @ObservationIgnored private var generation = 0

    /// - Parameters:
    ///   - backend: The Explore API.
    ///   - beforeRanking: Runs before each new ranking is asked for, to log the cards viewed so far.
    init(backend: any ExploreBackend, beforeRanking: @escaping () async -> Void = {}) {
        self.backend = backend
        self.beforeRanking = beforeRanking
    }

    /// The ranking a showing product came from, to log it as viewed.
    ///
    /// - Parameter productID: The product.
    func requestID(for productID: String) -> String? {
        requestIDs[productID]
    }

    /// Loads the first page unless the feed is already showing, so returning to the tab keeps its place.
    func loadIfNeeded() async {
        guard phase != .loaded else { return }
        await refresh()
    }

    /// Ranks again and replaces the feed with the new ranking's first page.
    ///
    /// A failed refresh keeps the loaded feed, which can still load more, and sets ``toast``. When refreshes
    /// overlap, only the latest one counts.
    func refresh() async {
        if phase == .failed { phase = .loading }
        refreshes += 1
        let current = refreshes
        await beforeRanking()
        guard current == refreshes else { return }
        do {
            let page = try await backend.page(after: nil)
            guard current == refreshes else { return }
            generation += 1
            moreTask = nil
            products = []
            requestIDs = [:]
            append(page)
            loadMoreFailed = false
            phase = .loaded
        } catch {
            guard current == refreshes, !TagAPI.isCancellation(error) else { return }
            if phase == .loaded {
                toast = .failure(Self.refreshFailedMessage)
            } else {
                phase = .failed
            }
        }
    }

    /// Loads the next page, if there is one, and adds its products below. While a page is loading, waits for it.
    ///
    /// The page is dropped when a refresh replaced the feed while it was out. A failure sets ``loadMoreFailed``.
    func loadMore() async {
        if let moreTask { return await moreTask.value }
        guard hasMore else { return }
        let task = Task { await fetchMore() }
        moreTask = task
        await task.value
    }

    private func fetchMore() async {
        let current = generation
        defer { if current == generation { moreTask = nil } }
        let shown = products.count
        var cursor = nextCursor
        var restarted = false
        loadMoreFailed = false
        do {
            repeat {
                let page: ExplorePage
                do {
                    page = try await backend.page(after: cursor)
                } catch ExploreError.feedExpired where !restarted {
                    guard current == generation else { return }
                    restarted = true
                    await beforeRanking()
                    guard current == generation else { return }
                    page = try await backend.page(after: nil)
                }
                guard current == generation else { return }
                append(page)
                cursor = page.nextCursor
            } while products.count == shown && cursor != nil
        } catch {
            if current == generation { loadMoreFailed = true }
        }
    }

    private func append(_ page: ExplorePage) {
        for product in page.products where requestIDs[product.id] == nil {
            requestIDs[product.id] = page.requestID
            products.append(product)
        }
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
    }
}
