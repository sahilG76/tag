import APIClient
import Foundation
import Observation

/// The Friends feed: a card per friend and per shared board, newest first, loaded a page at a time.
///
/// A refresh swaps the feed in whole, only once it succeeds, and drops any page still on its way. Cards of someone or
/// something the viewer can no longer see leave at once.
@MainActor
@Observable
final class FriendsFeedModel {
    /// Where the feed is in loading its first page.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// The toast after a failed pull to refresh of a feed that stays on screen.
    static let refreshFailedMessage = "Couldn't refresh your feed — try again"

    private(set) var phase: Phase = .loading
    private(set) var cards: [FeedCard] = []
    /// Tells the two empty feeds apart.
    private(set) var hasFriends = false
    /// The first page's time, to mark the feed seen with; `nil` until it loads.
    private(set) var asOf: Date?
    /// Whether more pages are left to load.
    private(set) var hasMore = false
    /// Whether the last attempt to load another page failed.
    private(set) var loadMoreFailed = false
    /// The latest failed refresh's toast.
    private(set) var toast: TagStore.Toast?

    @ObservationIgnored private let backend: any FriendsBackend
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    @ObservationIgnored private var refreshes = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var seen: Date?

    /// - Parameter backend: The friends API.
    init(backend: any FriendsBackend) {
        self.backend = backend
    }

    /// Reads the feed again and replaces it.
    ///
    /// A failed refresh keeps the loaded feed. When refreshes overlap, only the latest one counts.
    ///
    /// - Parameter quietly: Whether a failure that keeps the loaded feed shows no toast.
    func refresh(quietly: Bool = false) async {
        if phase == .failed { phase = .loading }
        refreshes += 1
        let current = refreshes
        do {
            let page = try await backend.feed(after: nil)
            guard current == refreshes else { return }
            abandonNextPage()
            cards = []
            append(page)
            hasFriends = page.hasFriends
            asOf = page.asOf
            loadMoreFailed = false
            phase = .loaded
        } catch {
            guard current == refreshes, !TagAPI.isCancellation(error) else { return }
            if phase != .loaded {
                phase = .failed
            } else if !quietly {
                toast = .failure(Self.refreshFailedMessage)
            }
        }
    }

    /// Loads the next page, if there is one, and adds its cards below. While a page is loading, waits for it.
    func loadMore() async {
        if let moreTask { return await moreTask.value }
        guard hasMore else { return }
        let task = Task { await fetchMore() }
        moreTask = task
        await task.value
    }

    /// Records that the viewer saw the feed on screen, once per refresh. The dots stay until the next refresh, and a
    /// failure is left to the next visit.
    func markSeen() async {
        guard let asOf, asOf != seen else { return }
        do {
            try await backend.markFeedSeen(asOf: asOf)
            seen = asOf
        } catch {}
    }

    /// Takes a person's cards out at once, after the viewer unfriended them or their profile stopped being available,
    /// then reads the feed again.
    ///
    /// - Parameter friendID: The person.
    func forget(friendID: String) async {
        cards.removeAll { $0.friend.id == friendID }
        abandonNextPage()
        await refresh(quietly: true)
    }

    /// Takes a board's card and Tags out at once, after the board stopped being available, then reads the feed again.
    ///
    /// - Parameter boardID: The board.
    func forget(boardID: String) async {
        cards = cards.compactMap { card in
            guard card.sharedBoard?.id != boardID else { return nil }
            var kept = card
            kept.items.removeAll { $0.board.id == boardID }
            return kept.items.isEmpty ? nil : kept
        }
        abandonNextPage()
        await refresh(quietly: true)
    }

    private func abandonNextPage() {
        generation += 1
        moreTask = nil
    }

    private func fetchMore() async {
        let current = generation
        defer { if current == generation { moreTask = nil } }
        let shown = cards.count
        loadMoreFailed = false
        do {
            repeat {
                let page = try await backend.feed(after: nextCursor)
                guard current == generation else { return }
                append(page)
            } while cards.count == shown && hasMore
        } catch {
            if current == generation { loadMoreFailed = true }
        }
    }

    private func append(_ page: FeedPage) {
        var known = Set(cards.map(\.id))
        cards += page.cards.filter { known.insert($0.id).inserted }
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
    }
}
