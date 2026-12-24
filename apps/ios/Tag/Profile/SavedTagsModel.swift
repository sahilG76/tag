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

    init(backend: any BoardsBackend) {
        self.backend = backend
    }

    /// Fetches the first page, keeping Tags already on screen while it refreshes.
    func load() async {
        if phase == .failed { phase = .loading }
        do {
            let page = try await backend.tags(after: nil)
            guard !Task.isCancelled else { return }
            tags = page.tags
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
            phase = .loaded
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if tags.isEmpty { phase = .failed }
        }
    }

    /// Fetches the next page, if there is one and none is loading, and appends it.
    func loadMore() async {
        guard let cursor = nextCursor, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        guard let page = try? await backend.tags(after: cursor), !Task.isCancelled else { return }
        let known = Set(tags.map(\.id))
        tags += page.tags.filter { !known.contains($0.id) }
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
    }
}
