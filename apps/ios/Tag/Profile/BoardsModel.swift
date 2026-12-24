import APIClient
import Foundation
import Observation

/// Profile's Boards tab: the viewer's boards in Recent or Custom order, creating boards, switching who can see one,
/// and reordering them in Custom order.
///
/// Each board's visibility is written one change at a time, sending the latest wanted value. Board moves are queued
/// and placed after their neighbor as it is when sent. A failed write undoes only its own change.
@MainActor
@Observable
final class BoardsModel {
    /// Where the Boards tab is in loading its boards.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
    }

    /// The `UserDefaults` key for the chosen sort.
    static let sortKey = "profile.boardSort"

    private(set) var phase: Phase = .loading
    /// The order asked for.
    private(set) var sort: BoardSort
    /// The order the boards on screen are in, once any have loaded.
    private(set) var loadedSort: BoardSort?
    var toast: TagStore.Toast?

    private var confirmedBoards: [BoardSummary] = []
    private var visibilities: [String: LatestWrite<BoardVisibility>] = [:]

    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var orderVersion = 0
    @ObservationIgnored private var moveQueue: [(boardID: String, previousNeighbor: String?)] = []
    @ObservationIgnored private var sendingMoves = false

    /// - Parameters:
    ///   - backend: The boards API.
    ///   - defaults: Where the chosen sort is remembered.
    init(backend: any BoardsBackend, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.defaults = defaults
        sort = defaults.string(forKey: Self.sortKey).flatMap(BoardSort.init(rawValue:)) ?? .recent
    }

    /// The boards as they show now, pending visibility changes included.
    var boards: [BoardSummary] {
        confirmedBoards.map { board in
            var shown = board
            if let visibility = visibilities[board.id] { shown.visibility = visibility.current }
            return shown
        }
    }

    /// Whether Reorder boards can open: only once the Custom order is on screen.
    var canReorder: Bool {
        loadedSort == .custom && sort == .custom && !boards.isEmpty
    }

    // MARK: - Loading

    /// Fetches the boards in the current sort.
    ///
    /// A failed refresh keeps whatever had loaded, an empty list included. Visibility and order changed while the
    /// fetch was out keep their new values.
    ///
    /// - Returns: Whether the fetch succeeded.
    @discardableResult
    func load() async -> Bool {
        if phase == .failed { phase = .loading }
        let requested = sort
        let startOrder = orderVersion
        let startVisibility = visibilities.mapValues(\.version)
        do {
            let fetched = try await backend.boards(sort: requested)
            guard !Task.isCancelled, requested == sort else { return false }
            apply(fetched, keepOrder: startOrder != orderVersion || sendingMoves, startVisibility: startVisibility)
            loadedSort = requested
            phase = .loaded
            return true
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return false }
            if phase != .loaded { phase = .failed }
            return false
        }
    }

    /// Switches between Recent and Custom order. When the new order can't load, it goes back with a toast.
    ///
    /// - Parameter newSort: The order to show.
    func switchSort(to newSort: BoardSort) async {
        guard newSort != sort else { return }
        let previous = sort
        sort = newSort
        guard await load() else {
            guard sort == newSort, !Task.isCancelled else { return }
            sort = previous
            toast = .failure("Couldn't show \(newSort.title) order — try again")
            return
        }
        defaults.set(newSort.rawValue, forKey: Self.sortKey)
    }

    private func apply(_ fetched: [BoardSummary], keepOrder: Bool, startVisibility: [String: Int]) {
        for board in fetched {
            if let writer = visibilities[board.id] {
                writer.applyRead(board.visibility, startedAt: startVisibility[board.id] ?? -1)
            } else {
                visibilities[board.id] = LatestWrite(confirmed: board.visibility)
            }
        }
        guard keepOrder else {
            confirmedBoards = fetched
            return
        }
        let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = confirmedBoards.compactMap { byID[$0.id] }
        let keptIDs = Set(kept.map(\.id))
        confirmedBoards = fetched.filter { !keptIDs.contains($0.id) } + kept
    }

    // MARK: - Creating

    /// Creates a private, empty board and puts it first.
    ///
    /// - Parameter name: The board's name.
    /// - Returns: The new board, or `nil` when it couldn't be made.
    func create(name: String) async -> BoardSummary? {
        guard let board = try? await backend.createBoard(name: name) else { return nil }
        insert(created: board)
        Analytics.capture(.boardCreated)
        return board
    }

    /// Puts a board created elsewhere, such as from the save sheet, first in the list.
    ///
    /// - Parameter board: The new board.
    func insert(created board: BoardSummary) {
        guard !confirmedBoards.contains(where: { $0.id == board.id }) else { return }
        visibilities[board.id] = LatestWrite(confirmed: board.visibility)
        confirmedBoards.insert(board, at: 0)
        phase = .loaded
    }

    // MARK: - Visibility

    /// Switches a board between private and friends-visible, at once with its toast, then saves it.
    ///
    /// A failed save puts back only that board's confirmed visibility.
    ///
    /// - Parameter boardID: The board to switch.
    func toggleVisibility(of boardID: String) async {
        guard let board = boards.first(where: { $0.id == boardID }) else { return }
        await setVisibility(board.visibility.toggled, of: boardID)
    }

    /// Shows a board's visibility at once with its toast, then saves it, such as from the "Share with friends?"
    /// prompt. A failed save puts back only that board's confirmed visibility.
    ///
    /// - Parameters:
    ///   - value: The visibility the person wants.
    ///   - boardID: The board.
    func setVisibility(_ value: BoardVisibility, of boardID: String) async {
        guard let board = boards.first(where: { $0.id == boardID }), board.visibility != value else { return }
        let writer = visibilities[boardID] ?? LatestWrite(confirmed: board.visibility)
        visibilities[boardID] = writer
        toast = .success(value.toast(boardName: board.name))
        let backend = backend
        await writer.request(value) { wanted in
            let answer = try await backend.setVisibility(wanted, of: boardID)
            Analytics.capture(.boardVisibilityChanged, properties: ["visibility": answer.visibility.rawValue])
            return answer.visibility
        } failed: { [weak self] _, _ in
            self?.toast = .failure("Couldn't change who can see \(board.name) — try again")
        }
    }

    /// Takes a board as it is after changes on its own screen.
    ///
    /// Its name, Tag count and cover replace the ones here; its visibility does too unless a change made here is
    /// still being saved.
    ///
    /// - Parameter board: The board as it is now.
    func update(_ board: BoardSummary) {
        guard let index = confirmedBoards.firstIndex(where: { $0.id == board.id }) else { return }
        confirmedBoards[index].name = board.name
        confirmedBoards[index].tagCount = board.tagCount
        confirmedBoards[index].cover = board.cover
        if let writer = visibilities[board.id] {
            writer.applyRead(board.visibility, startedAt: writer.version)
        }
    }

    // MARK: - Custom order

    /// Moves a board in the Custom order, at once, then saves the move.
    ///
    /// Moves are sent one at a time, each placed after its neighbor as it is when sent. A failed move puts back
    /// only that board, after the neighbor it had, and shows a failure toast; later moves stay.
    ///
    /// - Parameters:
    ///   - source: The offsets of the boards being moved, as `onMove` gives them. Only one board moves at a time.
    ///   - destination: The offset to move them to, as `onMove` gives it.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) async {
        guard let from = source.first, confirmedBoards.indices.contains(from) else { return }
        let moved = confirmedBoards[from]
        let previousNeighbor = from > 0 ? confirmedBoards[from - 1].id : nil
        confirmedBoards.move(fromOffsets: source, toOffset: destination)
        guard confirmedBoards.firstIndex(of: moved) != from else { return }
        orderVersion += 1
        moveQueue.removeAll { $0.boardID == moved.id }
        moveQueue.append((moved.id, previousNeighbor))
        await sendMoves()
    }

    private func sendMoves() async {
        guard !sendingMoves else { return }
        sendingMoves = true
        defer { sendingMoves = false }
        while !moveQueue.isEmpty {
            let move = moveQueue.removeFirst()
            guard let index = confirmedBoards.firstIndex(where: { $0.id == move.boardID }) else { continue }
            let after = index > 0 ? confirmedBoards[index - 1].id : nil
            do {
                try await backend.moveBoard(move.boardID, after: after)
            } catch {
                guard !moveQueue.contains(where: { $0.boardID == move.boardID }) else { continue }
                putBack(move.boardID, after: move.previousNeighbor)
                toast = .failure("Couldn't save the new order — try again")
            }
        }
    }

    private func putBack(_ boardID: String, after neighbor: String?) {
        guard let index = confirmedBoards.firstIndex(where: { $0.id == boardID }) else { return }
        let board = confirmedBoards.remove(at: index)
        let target = neighbor.flatMap { id in confirmedBoards.firstIndex(where: { $0.id == id }).map { $0 + 1 } } ?? 0
        confirmedBoards.insert(board, at: target)
        orderVersion += 1
    }
}
