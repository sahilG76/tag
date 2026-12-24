import APIClient
import Foundation
import Observation

/// Profile's Boards tab: the viewer's boards in Recent or Custom order, creating boards, switching who can see one,
/// and reordering them in Custom order.
@MainActor
@Observable
final class BoardsModel {
    /// Where the Boards tab is in loading its boards.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    private(set) var phase: Phase = .loading
    private(set) var boards: [BoardSummary] = []
    var toast: ProfileToast?

    @ObservationIgnored private let backend: any BoardsBackend

    init(backend: any BoardsBackend) {
        self.backend = backend
    }

    /// Fetches the boards, keeping the ones shown on screen while it refreshes.
    ///
    /// - Parameter sort: The order to show them in.
    func load(sort: BoardSort) async {
        if phase == .failed { phase = .loading }
        do {
            let boards = try await backend.boards(sort: sort)
            guard !Task.isCancelled else { return }
            self.boards = boards
            phase = .loaded
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if boards.isEmpty { phase = .failed }
        }
    }

    /// Creates a private, empty board and puts it first.
    ///
    /// - Parameter name: The board's name.
    /// - Returns: The new board, or `nil` when it couldn't be made (a failure toast shows).
    func create(name: String) async -> BoardSummary? {
        do {
            let board = try await backend.createBoard(name: name)
            boards.insert(board, at: 0)
            phase = .loaded
            Analytics.capture(.boardCreated)
            return board
        } catch {
            toast = .failure("Couldn't create the board — try again")
            return nil
        }
    }

    /// Switches a board between private and friends-visible, at once, then saves it.
    ///
    /// Shows the visibility toast; on failure the board goes back and a failure toast shows.
    ///
    /// - Parameter boardID: The board to switch.
    func toggleVisibility(of boardID: String) async {
        guard let index = boards.firstIndex(where: { $0.id == boardID }) else { return }
        let previous = boards[index]
        let visibility = previous.visibility.toggled
        boards[index].visibility = visibility
        toast = .success(visibility.toast(boardName: previous.name))
        do {
            _ = try await backend.setVisibility(visibility, of: boardID)
            Analytics.capture(.boardVisibilityChanged, properties: ["visibility": visibility.rawValue])
        } catch {
            if let current = boards.firstIndex(where: { $0.id == boardID }) { boards[current] = previous }
            toast = .failure("Couldn't change who can see \(previous.name) — try again")
        }
    }

    /// Replaces a board after it changed elsewhere, such as on its own screen.
    ///
    /// - Parameter board: The board as it is now.
    func update(_ board: BoardSummary) {
        guard let index = boards.firstIndex(where: { $0.id == board.id }) else { return }
        boards[index] = board
    }

    /// Moves boards in the Custom order, at once, then saves the move.
    ///
    /// On failure the boards go back to the order they had and a failure toast shows.
    ///
    /// - Parameters:
    ///   - source: The offsets of the boards being moved, as `onMove` gives them. Only one board moves at a time.
    ///   - destination: The offset to move them to, as `onMove` gives it.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) async {
        guard let from = source.first else { return }
        let previous = boards
        let moved = boards[from]
        boards.move(fromOffsets: source, toOffset: destination)
        guard let to = boards.firstIndex(of: moved), to != from else { return }
        let after = to > 0 ? boards[to - 1].id : nil
        do {
            try await backend.moveBoard(moved.id, after: after)
        } catch {
            boards = previous
            toast = .failure("Couldn't save the new order — try again")
        }
    }
}
