import APIClient
import Foundation
import Observation

/// Profile's Boards tab: the viewer's boards in Recent or Custom order, creating, renaming and deleting boards, switching
/// who can see one, and reordering them in Custom order.
///
/// It owns one ``LatestWrite`` per board for its name and one for its visibility, shared by the board card, the board's
/// own screen and the "Share with friends?" prompt, so each has one writer. Writes go one change at a time, sending the
/// latest wanted value. Board moves are queued, and each is placed after the nearest board above it that isn't itself
/// waiting to move, so the server ends in the order on screen. A failed write undoes only its own change. A deleted
/// board never comes back, even from a fetch that started before the delete.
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
    /// The longest board name the deleted toast shows whole, so the rest of it fits at every standard text size.
    static let deletedNameLimit = 12
    /// How many times a move of a board, or of a Tag on one, is sent before the failure toast shows.
    static let moveAttempts = 3

    private(set) var phase: Phase = .loading
    /// The order asked for.
    private(set) var sort: BoardSort
    /// The order the boards on screen are in, once any have loaded.
    private(set) var loadedSort: BoardSort?
    /// Goes up each time a new board name is saved, so lists that show board names load again.
    private(set) var renames = 0
    var toast: TagStore.Toast?

    private var confirmedBoards: [BoardSummary] = []
    private var names: [String: LatestWrite<String>] = [:]
    private var visibilities: [String: LatestWrite<BoardVisibility>] = [:]
    private var idsAboveDeleted: [String: [String]] = [:]

    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private var orderVersion = 0
    @ObservationIgnored private var created: [BoardSummary] = []
    @ObservationIgnored private var moveQueue: [(boardID: String, previousNeighbor: String?)] = []
    @ObservationIgnored private var sendingMoves = false
    @ObservationIgnored private var deletions: [String: Task<Bool, Never>] = [:]

    /// - Parameters:
    ///   - backend: The boards API.
    ///   - defaults: Where the chosen sort is remembered.
    ///   - retryDelay: The wait between board move attempts.
    init(backend: any BoardsBackend, defaults: UserDefaults = .standard, retryDelay: Duration = .seconds(1)) {
        self.backend = backend
        self.defaults = defaults
        self.retryDelay = retryDelay
        sort = defaults.string(forKey: Self.sortKey).flatMap(BoardSort.init(rawValue:)) ?? .recent
    }

    /// The boards as they show now, pending names and visibility changes included.
    var boards: [BoardSummary] {
        confirmedBoards.map { board in
            var shown = board
            if let name = names[board.id] { shown.name = name.current }
            if let visibility = visibilities[board.id] { shown.visibility = visibility.current }
            return shown
        }
    }

    /// The one name writer for a board, made from the board's name the first time it is asked for.
    ///
    /// - Parameter board: The board.
    /// - Returns: The writer every screen uses for this board.
    func nameWriter(for board: BoardSummary) -> LatestWrite<String> {
        if let writer = names[board.id] { return writer }
        let writer = LatestWrite(confirmed: board.name)
        names[board.id] = writer
        return writer
    }

    /// The one visibility writer for a board, made from the board's visibility the first time it is asked for.
    ///
    /// - Parameter board: The board.
    /// - Returns: The writer every screen uses for this board.
    func visibilityWriter(for board: BoardSummary) -> LatestWrite<BoardVisibility> {
        if let writer = visibilities[board.id] { return writer }
        let writer = LatestWrite(confirmed: board.visibility)
        visibilities[board.id] = writer
        return writer
    }

    /// Whether Reorder boards can open: only once the Custom order is on screen.
    var canReorder: Bool {
        loadedSort == .custom && sort == .custom && !boards.isEmpty
    }

    // MARK: - Loading

    /// Fetches the boards in the current sort.
    ///
    /// A failed refresh keeps whatever had loaded, an empty list included. Names, visibility and order changed
    /// while the fetch was out keep their new values.
    ///
    /// - Parameter quietly: Whether to skip the toast when boards already showing can't be refreshed.
    /// - Returns: Whether the fetch succeeded.
    @discardableResult
    func load(quietly: Bool = true) async -> Bool {
        if phase == .failed { phase = .loading }
        let requested = sort
        let startOrder = orderVersion
        let startCreated = created.count
        let startNames = names.mapValues(\.version)
        let startVisibility = visibilities.mapValues(\.version)
        do {
            let fetched = try await backend.boards(sort: requested)
            guard !Task.isCancelled, requested == sort else { return false }
            let fetchedIDs = Set(fetched.map(\.id))
            let missingNew = created[startCreated...].filter { !fetchedIDs.contains($0.id) }
            apply(
                missingNew.reversed() + fetched,
                keepOrder: startOrder != orderVersion || sendingMoves,
                startNames: startNames,
                startVisibility: startVisibility
            )
            loadedSort = requested
            phase = .loaded
            return true
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return false }
            if phase != .loaded {
                phase = .failed
            } else if !quietly {
                toast = .failure("Couldn't refresh your boards — try again")
            }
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

    private func apply(
        _ answer: [BoardSummary], keepOrder: Bool, startNames: [String: Int], startVisibility: [String: Int]
    ) {
        let fetched = answer.filter { !wasDeleted($0.id) }
        for board in fetched {
            nameWriter(for: board).applyRead(board.name, startedAt: startNames[board.id] ?? -1)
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

    /// Creates an empty board and puts it first.
    ///
    /// - Parameters:
    ///   - name: The board's name.
    ///   - visibility: Who can see it.
    /// - Returns: The new board, or `nil` when it couldn't be made.
    func create(name: String, visibility: BoardVisibility) async -> BoardSummary? {
        guard let board = try? await backend.createBoard(name: name, visibility: visibility) else { return nil }
        insert(created: board)
        Analytics.capture(.boardCreated)
        return board
    }

    /// Puts a board created elsewhere, such as from the save sheet, first in the list.
    ///
    /// - Parameter board: The new board.
    func insert(created board: BoardSummary) {
        guard !wasDeleted(board.id), !confirmedBoards.contains(where: { $0.id == board.id }) else { return }
        created.append(board)
        _ = nameWriter(for: board)
        _ = visibilityWriter(for: board)
        confirmedBoards.insert(board, at: 0)
        phase = .loaded
    }

    // MARK: - Deleting

    /// Deletes a board, then takes it out of the list. Its Tags stay in Tags.
    ///
    /// A board the server no longer has counts as deleted. On any other failure the board stays as it was.
    ///
    /// - Parameter board: The board to delete.
    /// - Returns: Whether the board is gone.
    func delete(_ board: BoardSummary) async -> Bool {
        let deletion = Task { await sendDelete(of: board) }
        deletions[board.id] = deletion
        defer { deletions[board.id] = nil }
        return await deletion.value
    }

    private func sendDelete(of board: BoardSummary) async -> Bool {
        do {
            try await backend.deleteBoard(board.id)
        } catch BoardsError.notFound {
        } catch {
            return false
        }
        idsAboveDeleted[board.id] = confirmedBoards.prefix { $0.id != board.id }.map(\.id)
        moveQueue.removeAll { $0.boardID == board.id }
        confirmedBoards.removeAll { $0.id == board.id }
        toast = .success(Self.deletedMessage(board))
        return true
    }

    /// The toast after a board is deleted, with a long name cut short so it fits two lines at every standard text size.
    ///
    /// - Parameter board: The deleted board.
    /// - Returns: e.g. `Deleted Living room… Its Tags are still in your Tags.`, or only the first part for an empty board.
    static func deletedMessage(_ board: BoardSummary) -> String {
        guard board.tagCount > 0 else { return "Deleted \(board.name)" }
        guard board.name.count > deletedNameLimit else { return "Deleted \(board.name). Its Tags are still in your Tags." }
        let start = board.name.prefix(deletedNameLimit - 1).trimmingCharacters(in: .whitespaces)
        return "Deleted \(start)… Its Tags are still in your Tags."
    }

    private func isGone(_ boardID: String) async -> Bool {
        if let deletion = deletions[boardID] { return await deletion.value }
        return wasDeleted(boardID)
    }

    /// Whether a board was deleted in this session, so nothing loaded or picked earlier brings it back.
    ///
    /// - Parameter boardID: The board.
    func wasDeleted(_ boardID: String) -> Bool {
        idsAboveDeleted[boardID] != nil
    }

    // MARK: - Renaming

    /// Shows a board's new name at once, then saves it.
    ///
    /// A failed save brings back that board's last known name with a toast, then reloads the boards to learn what the
    /// server has, since it may have applied the write.
    ///
    /// - Parameters:
    ///   - board: The board to rename.
    ///   - name: Its new name, trimmed and within ``NameBoardSheet/maxLength``.
    func rename(_ board: BoardSummary, to name: String) async {
        let writer = nameWriter(for: board)
        guard writer.current != name || !writer.isConfirmedKnown else { return }
        let backend = backend
        let boardID = board.id
        await writer.request(name) { [weak self] wanted in
            let saved = try await backend.rename(boardID, to: wanted).name
            self?.renames += 1
            return saved
        } failed: { [weak self] _, _ in
            guard let self, !wasDeleted(boardID) else { return }
            toast = .failure("Couldn't rename the board — try again")
            Task { await self.load() }
        }
    }

    // MARK: - Visibility

    /// Switches a board between private and friends-visible, at once with its toast, then saves it.
    ///
    /// A failed save puts back only that board's confirmed visibility.
    ///
    /// - Parameter boardID: The board to switch.
    func toggleVisibility(of boardID: String) async {
        guard let board = boards.first(where: { $0.id == boardID }) else { return }
        await setVisibility(board.visibility.toggled, of: board)
    }

    /// Shows a board's visibility at once with its toast, then saves it, from its card, its own screen or the
    /// "Share with friends?" prompt.
    ///
    /// A failed save puts back only that board's last known visibility, then reloads the boards to learn what the
    /// server has, since it may have applied the write.
    ///
    /// - Parameters:
    ///   - value: The visibility the person wants.
    ///   - board: The board, for its id, name and current visibility.
    func setVisibility(_ value: BoardVisibility, of board: BoardSummary) async {
        let writer = visibilityWriter(for: board)
        guard writer.current != value || !writer.isConfirmedKnown else { return }
        toast = .success(value.toast(boardName: board.name))
        let backend = backend
        let boardID = board.id
        await writer.request(value) { wanted in
            let answer = try await backend.setVisibility(wanted, of: boardID)
            Analytics.capture(.boardVisibilityChanged, properties: ["visibility": answer.visibility.rawValue])
            return answer.visibility
        } failed: { [weak self] _, _ in
            guard let self, !wasDeleted(boardID) else { return }
            toast = .failure("Couldn't change who can see \(board.name) — try again")
            Task { await self.load() }
        }
    }

    /// Takes a board as it is after changes on its own screen.
    ///
    /// Its Tag count and cover replace the ones here. Its name and visibility need nothing: both screens share one
    /// writer for each.
    ///
    /// - Parameter board: The board as it is now.
    func update(_ board: BoardSummary) {
        guard let index = confirmedBoards.firstIndex(where: { $0.id == board.id }) else { return }
        confirmedBoards[index].tagCount = board.tagCount
        confirmedBoards[index].cover = board.cover
    }

    // MARK: - Custom order

    /// Moves a board in the Custom order, at once, then saves the move.
    ///
    /// Moves are sent one at a time, each placed after the nearest board above it that isn't itself waiting to move,
    /// so the server ends in the order on screen. A failed move keeps the new order and is sent again. After
    /// ``moveAttempts`` tries only that board goes back, after the neighbor it had, and a failure toast shows; later
    /// moves stay. A move of a board deleted meanwhile is dropped, and one placed after
    /// a deleted board is sent again after the next one above it.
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
            await send(moveQueue.removeFirst())
        }
    }

    private func send(_ move: (boardID: String, previousNeighbor: String?)) async {
        for attempt in 1...Self.moveAttempts {
            guard confirmedBoards.contains(where: { $0.id == move.boardID }) else { return }
            let waiting = Set(moveQueue.map(\.boardID))
            let after = Self.settledNeighbor(before: move.boardID, in: confirmedBoards.map(\.id), skipping: waiting)
            do {
                try await backend.moveBoard(move.boardID, after: after)
                return
            } catch {
                if await isGone(move.boardID) { return }
                let neighborGone = if let after { await isGone(after) } else { false }
                guard !moveQueue.contains(where: { $0.boardID == move.boardID }) else { return }
                if neighborGone {
                    moveQueue.insert(move, at: 0)
                    return
                }
                guard attempt < Self.moveAttempts else {
                    putBack(move.boardID, after: move.previousNeighbor)
                    toast = .failure("Couldn't save the new order — try again")
                    return
                }
                try? await Task.sleep(for: retryDelay)
            }
        }
    }

    /// The nearest id above `id` that isn't waiting to move, which the server already has in place.
    ///
    /// - Parameters:
    ///   - id: The item being placed.
    ///   - order: Every id in the order on screen.
    ///   - waiting: Ids still waiting to be placed.
    /// - Returns: The id to place `id` right after, or `nil` to place it first.
    static func settledNeighbor(before id: String, in order: [String], skipping waiting: Set<String>) -> String? {
        guard let index = order.firstIndex(of: id) else { return nil }
        return order[..<index].last { !waiting.contains($0) }
    }

    private func putBack(_ boardID: String, after neighbor: String?) {
        guard let index = confirmedBoards.firstIndex(where: { $0.id == boardID }) else { return }
        let board = confirmedBoards.remove(at: index)
        let candidates = neighbor.map { (idsAboveDeleted[$0] ?? []) + [$0] } ?? []
        let target = candidates.reversed().lazy
            .compactMap { id in self.confirmedBoards.firstIndex { $0.id == id } }
            .first.map { $0 + 1 } ?? 0
        confirmedBoards.insert(board, at: target)
        orderVersion += 1
    }
}
