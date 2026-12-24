import APIClient
import Foundation
import Observation

/// The viewer's Tags, newest first, loaded a page at a time. Backs the Tags tab and the Add Tags picker.
@MainActor
@Observable
final class SavedTagsModel {
    /// Where the list is in loading its first page.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    private(set) var phase: Phase = .loading
    private(set) var tags: [SavedTag] = []
    /// Whether more pages are left to load.
    private(set) var hasMore = false

    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var loadingMore = false
    @ObservationIgnored private var generation = 0

    init(backend: any BoardsBackend) {
        self.backend = backend
    }

    /// Fetches the list again, as many Tags as are showing (at least one page), and swaps it in whole.
    ///
    /// Keeping the length means returning to the list never cuts it short. A failed refresh keeps whatever had
    /// loaded, an empty list included.
    func load() async {
        if phase == .failed { phase = .loading }
        generation += 1
        let current = generation
        let wanted = max(tags.count, 1)
        var fetched: [SavedTag] = []
        var cursor: String?
        do {
            repeat {
                let page = try await backend.tags(after: cursor)
                guard !Task.isCancelled, current == generation else { return }
                fetched = Self.appending(page.tags, to: fetched)
                cursor = page.nextCursor
            } while cursor != nil && fetched.count < wanted
            tags = fetched
            nextCursor = cursor
            hasMore = cursor != nil
            phase = .loaded
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error), current == generation else { return }
            if phase != .loaded { phase = .failed }
        }
    }

    /// Fetches the next page, if there is one and none is loading, and appends it.
    ///
    /// The page is dropped when the list was reloaded while it was out.
    ///
    /// - Returns: Whether a page was appended.
    @discardableResult
    func loadMore() async -> Bool {
        guard let cursor = nextCursor, !loadingMore else { return false }
        loadingMore = true
        defer { loadingMore = false }
        let current = generation
        guard let page = try? await backend.tags(after: cursor),
              !Task.isCancelled, current == generation, nextCursor == cursor else { return false }
        tags = Self.appending(page.tags, to: tags)
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
        return true
    }

    private static func appending(_ page: [SavedTag], to list: [SavedTag]) -> [SavedTag] {
        let known = Set(list.map(\.id))
        return list + page.filter { !known.contains($0.id) }
    }
}
