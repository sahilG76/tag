import APIClient
import Foundation
import Observation

/// One of a friend's boards, read-only: its Tags in the friend's order.
@MainActor
@Observable
final class FriendBoardModel {
    /// Where the board is in loading.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
        /// The viewer can't see this board: private, deleted or no longer a friend's. Never says which.
        case notAvailable
    }

    private(set) var phase: Phase = .loading
    private(set) var name: String
    private(set) var products: [ProductCard] = []

    @ObservationIgnored private let id: String
    @ObservationIgnored private let backend: any FriendsBackend
    @ObservationIgnored private var loads = 0

    /// - Parameters:
    ///   - board: The board as the last screen named it, for the header while its Tags load.
    ///   - backend: The friends API.
    init(board: FriendBoardName, backend: any FriendsBackend) {
        id = board.id
        name = board.name
        self.backend = backend
    }

    /// The Tag count above the grid: `1 Tag` or `7 Tags`.
    var countLabel: String {
        products.count == 1 ? "1 Tag" : "\(products.count) Tags"
    }

    /// Reads the board and its Tags. A failed refresh keeps what had loaded, or that the board isn't available; only the latest of overlapping loads counts.
    func load() async {
        if phase == .failed { phase = .loading }
        loads += 1
        let current = loads
        do {
            let contents = try await backend.board(id)
            guard current == loads else { return }
            name = contents.board.name
            products = contents.items.map(\.product)
            phase = .loaded
        } catch FriendsError.notAvailable {
            guard current == loads else { return }
            name = ""
            products = []
            phase = .notAvailable
        } catch {
            guard current == loads, !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if phase == .loading { phase = .failed }
        }
    }
}
