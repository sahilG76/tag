import APIClient
import Foundation
import Observation

/// The Friends feed: a card per friend and per shared board, newest first, loaded a page at a time.
///
/// A pull to refresh swaps the feed in whole, only once it succeeds. A quiet refresh reads as far down as the viewer had
/// loaded: cards on screen are updated or dropped where they are, and newer ones wait until the viewer is at the top.
/// Cards of someone or something the viewer can no longer see leave at once.
@MainActor
@Observable
final class FriendsFeedModel {
    /// Where the feed is in loading its first page.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// Why a loaded feed has no cards.
    enum EmptyFeed: Equatable {
        case noFriends
        /// There are friends, but none has a Tag on a board the viewer can see.
        case nothingShared

        /// The headline over the empty feed.
        var title: String {
            switch self {
            case .noFriends: "Your feed is quiet"
            case .nothingShared: "Nothing shared with you yet"
            }
        }

        /// The line under ``title``.
        var message: String {
            switch self {
            case .noFriends: "Tag is better with friends. Invite a few and you'll see what they're tagging here."
            case .nothingShared: "Friends' boards start private. When a friend shares one with you, its Tags show up here."
            }
        }
    }

    /// The toast after a failed pull to refresh of a feed that stays on screen.
    static let refreshFailedMessage = "Couldn't refresh your feed — try again"

    private(set) var phase: Phase = .loading
    private(set) var cards: [FeedCard] = []
    /// Tells the two empty feeds apart, ``FriendsFeedModel/emptyFeed``.
    private(set) var hasFriends = false
    /// The time of the feed on screen, to mark it seen with; `nil` until it loads. Newer cards still waiting don't count.
    private(set) var asOf: Date?
    /// Whether more pages are left to load.
    private(set) var hasMore = false
    /// Whether the last attempt to load another page failed.
    private(set) var loadMoreFailed = false
    /// Changes with each page and refresh, so a spinner still on screen asks for the next page again.
    private(set) var pageID = 0
    /// The latest failed refresh's toast.
    private(set) var toast: TagStore.Toast?

    @ObservationIgnored private let backend: any FriendsBackend
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var moreTask: Task<Void, Never>?
    @ObservationIgnored private var refreshes = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var seen: Date?
    @ObservationIgnored private var isAtTop = true
    /// A newer feed than the one on screen, until the viewer is at the top.
    @ObservationIgnored private var waiting: Feed?

    private struct Feed {
        let cards: [FeedCard]
        let asOf: Date
    }

    /// Which empty feed to show, or `nil` while the feed has cards or hasn't loaded.
    var emptyFeed: EmptyFeed? {
        guard phase == .loaded, cards.isEmpty else { return nil }
        return hasFriends ? .nothingShared : .noFriends
    }

    /// - Parameter backend: The friends API.
    init(backend: any FriendsBackend) {
        self.backend = backend
    }

    /// Reads the feed again.
    ///
    /// A failed refresh keeps the loaded feed. When refreshes overlap, only the latest one counts.
    ///
    /// - Parameter quietly: Whether to keep the viewer's place and loaded pages, and show no toast on failure.
    func refresh(quietly: Bool = false) async {
        if phase == .failed { phase = .loading }
        refreshes += 1
        let current = refreshes
        do {
            let first = try await backend.feed(after: nil)
            var fresh = Self.unique(first.cards)
            var cursor = first.nextCursor
            if quietly {
                while let next = cursor, let oldest = cards.map(\.activityAt).min(), (fresh.last?.activityAt ?? .distantFuture) >= oldest {
                    guard current == refreshes else { return }
                    let page = try await backend.feed(after: next)
                    fresh = Self.unique(fresh + page.cards)
                    cursor = page.nextCursor
                }
            }
            guard current == refreshes else { return }
            abandonNextPage()
            show(Feed(cards: fresh, asOf: first.asOf), keepingPlace: quietly && !isAtTop && !cards.isEmpty)
            hasFriends = first.hasFriends
            nextCursor = cursor
            hasMore = cursor != nil
            loadMoreFailed = false
            pageID += 1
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

    /// Notes whether the feed is scrolled to its top, where newer cards that were waiting come in.
    func setAtTop(_ atTop: Bool) {
        isAtTop = atTop
        if atTop, let waiting { show(waiting, keepingPlace: false) }
    }

    /// Loads the next page, if there is one, and adds its cards below. While a page is loading, waits for it.
    func loadMore() async {
        if let moreTask { return await moreTask.value }
        guard hasMore else { return }
        let task = Task { await fetchMore() }
        moreTask = task
        await task.value
    }

    /// Records that the viewer saw the feed on screen, once per feed. The dots stay until the next refresh, and a
    /// failure is left to the next visit.
    ///
    /// - Parameter asOf: ``asOf`` of the feed that was on screen, or `nil` when none was.
    func markSeen(asOf: Date?) async {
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
        drop { $0.friend.id == friendID ? nil : $0 }
        abandonNextPage()
        await refresh(quietly: true)
    }

    /// Takes a board's card and Tags out at once, after the board stopped being available, then reads the feed again.
    ///
    /// - Parameter boardID: The board.
    func forget(boardID: String) async {
        drop { card in
            guard card.sharedBoard?.id != boardID else { return nil }
            var kept = card
            kept.items.removeAll { $0.board.id == boardID }
            return kept.items.isEmpty ? nil : kept
        }
        abandonNextPage()
        await refresh(quietly: true)
    }

    private func show(_ feed: Feed, keepingPlace: Bool) {
        guard keepingPlace else {
            cards = feed.cards
            asOf = feed.asOf
            waiting = nil
            return
        }
        let fresh = Dictionary(uniqueKeysWithValues: feed.cards.map { ($0.id, $0) })
        let oldest = cards.map(\.activityAt).min() ?? .distantPast
        let kept = cards.compactMap { fresh[$0.id] }
        guard !kept.isEmpty else { return show(feed, keepingPlace: false) }
        cards = Self.unique(kept + feed.cards.filter { $0.activityAt < oldest })
        waiting = feed
    }

    private func drop(_ keep: (FeedCard) -> FeedCard?) {
        cards = cards.compactMap(keep)
        if let feed = waiting { waiting = Feed(cards: feed.cards.compactMap(keep), asOf: feed.asOf) }
    }

    private static func unique(_ cards: [FeedCard]) -> [FeedCard] {
        var known = Set<String>()
        return cards.filter { known.insert($0.id).inserted }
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
        let waitingIDs = Set(waiting?.cards.map(\.id) ?? [])
        cards = Self.unique(cards + page.cards.filter { !waitingIDs.contains($0.id) })
        if let feed = waiting { waiting = Feed(cards: Self.unique(feed.cards + page.cards), asOf: feed.asOf) }
        pageID += 1
        nextCursor = page.nextCursor
        hasMore = page.nextCursor != nil
    }
}
