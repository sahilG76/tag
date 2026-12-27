import APIClient
import Foundation
import Observation

/// One of the viewer's boards: its Tags in board order, view and edit modes, who can see it, and adding,
/// removing and reordering Tags.
///
/// Every change shows at once. Visibility goes through the board's one writer in ``BoardsModel``, shared with its card
/// and the save sheet's prompt. Tag moves are queued, and each is placed after the nearest Tag above it that isn't
/// itself waiting to move, so the server ends in the order on screen. A failed write undoes only its own change, and
/// a refresh never overwrites a change still being saved; it runs again once the change is saved.
@MainActor
@Observable
final class BoardModel {
    /// Where the board is in loading its Tags.
    enum Phase: Equatable {
        case loading
        case loaded
        case failed
        /// The board was deleted or is no longer the viewer's.
        case gone
    }

    /// How many times a Tag move is sent before the failure toast shows.
    static let reorderAttempts = 3

    private(set) var items: [BoardItem] = []
    private(set) var phase: Phase = .loading
    /// Edit mode: drag to reorder, ✕ removes from this board.
    var isEditing = false
    var toast: TagStore.Toast?
    /// Whether the one-time "Share with friends?" prompt is up.
    var offersShare = false

    private var summary: BoardSummary
    private let visibility: LatestWrite<BoardVisibility>

    @ObservationIgnored private let boards: BoardsModel
    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let sharePrompt: SharePrompt
    @ObservationIgnored private let changes: TagBoardChanges
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private var itemsVersion = 0
    @ObservationIgnored private var itemWritesInFlight = 0
    @ObservationIgnored private var reloadWhenIdle = false
    @ObservationIgnored private var moveQueue: [String] = []
    @ObservationIgnored private var sendingMoves = false

    /// - Parameters:
    ///   - board: The board as Profile last saw it, shown in the header while its Tags load.
    ///   - boards: The viewer's boards, which own the board's visibility writer.
    ///   - backend: The boards API.
    ///   - sharePrompt: Records the one-time "Share with friends?" prompt.
    ///   - retryDelay: The wait between Tag move attempts.
    ///   - changes: Told when Tags start and finish joining or leaving this board, so the save sheet never saves an
    ///     old board list for them.
    init(
        board: BoardSummary,
        boards: BoardsModel,
        backend: any BoardsBackend,
        sharePrompt: SharePrompt,
        retryDelay: Duration = .seconds(1),
        changes: TagBoardChanges = .ignored
    ) {
        summary = board
        visibility = boards.visibilityWriter(for: board)
        self.boards = boards
        self.backend = backend
        self.sharePrompt = sharePrompt
        self.changes = changes
        self.retryDelay = retryDelay
    }

    /// The board as it shows now, pending changes included.
    var board: BoardSummary {
        var shown = summary
        shown.visibility = visibility.current
        return shown
    }

    /// The line under the board's name: `editing`, `private` or `friends can see`.
    var headerSubtitle: String {
        isEditing ? "editing" : board.visibility.headerLabel
    }

    /// The hint above the grid: the Tag count, or how to edit in edit mode.
    var hint: String {
        isEditing ? "Drag to reorder · ✕ removes from this board" : board.countLabel
    }

    // MARK: - Loading

    /// Fetches the board and its Tags.
    ///
    /// A failed refresh keeps whatever had loaded. Tags and visibility changed while the fetch was out keep their
    /// new values.
    func load() async {
        if phase == .failed { phase = .loading }
        let startItems = itemsVersion
        let startVisibility = visibility.version
        let idleAtStart = itemWritesInFlight == 0
        do {
            let contents = try await backend.board(summary.id)
            guard !Task.isCancelled else { return }
            summary.name = contents.board.name
            visibility.applyRead(contents.board.visibility, startedAt: startVisibility)
            if idleAtStart, itemWritesInFlight == 0, startItems == itemsVersion {
                items = contents.items
                summary.tagCount = contents.board.tagCount
                summary.cover = contents.board.cover
            } else {
                reloadWhenIdle = true
            }
            phase = .loaded
        } catch BoardsError.notFound {
            phase = .gone
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if phase != .loaded { phase = .failed }
        }
    }

    // MARK: - Visibility

    /// Switches the board between private and friends-visible, through its one writer.
    func toggleVisibility() async {
        await boards.setVisibility(board.visibility.toggled, of: board)
    }

    /// Makes the board friends-visible, from the "Share with friends?" prompt.
    func shareWithFriends() async {
        await boards.setVisibility(.friends, of: board)
    }

    // MARK: - Tags

    /// Moves a dragged Tag to where another Tag is, at once, then saves the move.
    ///
    /// Dragged forward, it lands right after the target; dragged back, right before it. Moves are sent one at a
    /// time, each placed after the nearest Tag above it that isn't itself waiting to move. A failed move is retried
    /// unless a later move of the same Tag replaced it, and the failure toast shows only after ``reorderAttempts``
    /// tries; the new order stays.
    ///
    /// - Parameters:
    ///   - tagID: The dragged Tag.
    ///   - targetID: The Tag it was dropped on.
    func move(_ tagID: String, onto targetID: String) async {
        guard tagID != targetID,
              let from = items.firstIndex(where: { $0.id == tagID }),
              let target = items.firstIndex(where: { $0.id == targetID }) else { return }
        let moved = items.remove(at: from)
        items.insert(moved, at: target)
        itemsVersion += 1
        moveQueue.removeAll { $0 == tagID }
        moveQueue.append(tagID)
        await sendMoves()
    }

    private func sendMoves() async {
        guard !sendingMoves else { return }
        sendingMoves = true
        itemWritesInFlight += 1
        while !moveQueue.isEmpty {
            let tagID = moveQueue.removeFirst()
            for attempt in 1...Self.reorderAttempts {
                guard items.contains(where: { $0.id == tagID }) else { break }
                let after = BoardsModel.settledNeighbor(before: tagID, in: items.map(\.id), skipping: Set(moveQueue))
                do {
                    try await backend.moveTag(tagID, on: summary.id, after: after)
                    break
                } catch BoardsError.notFound {
                    break
                } catch {
                    guard !moveQueue.contains(tagID), !boards.wasDeleted(summary.id) else { break }
                    guard attempt < Self.reorderAttempts else {
                        toast = .failure("Couldn't save the new order — try again")
                        break
                    }
                    try? await Task.sleep(for: retryDelay)
                }
            }
        }
        sendingMoves = false
        await finishItemWrite()
    }

    private func finishItemWrite() async {
        itemWritesInFlight -= 1
        guard itemWritesInFlight == 0, reloadWhenIdle else { return }
        reloadWhenIdle = false
        await load()
    }

    /// Takes a Tag off this board, at once, then saves it. It stays in Tags.
    ///
    /// A Tag the server says isn't on the board counts as removed. On any other failure the Tag goes back where it
    /// was, unless it is already back, and a failure toast shows.
    ///
    /// - Parameter tagID: The Tag to remove.
    func remove(_ tagID: String) async {
        guard let index = items.firstIndex(where: { $0.id == tagID }) else { return }
        let removed = items.remove(at: index)
        moveQueue.removeAll { $0 == tagID }
        summary.tagCount -= 1
        itemsVersion += 1
        itemWritesInFlight += 1
        changes.willChange([removed.product.id])
        var succeeded = true
        do {
            try await backend.removeTag(tagID, from: summary.id)
        } catch BoardsError.notFound {
        } catch {
            succeeded = false
            if !items.contains(where: { $0.id == tagID }) {
                items.insert(removed, at: min(index, items.count))
                itemsVersion += 1
            }
            summary.tagCount += 1
            toast = .failure("Couldn't remove \(removed.product.title) — try again")
        }
        changes.didChange([removed.product.id])
        if succeeded { await refreshCover() }
        await finishItemWrite()
    }

    /// Adds Tags from the Add Tags picker to the end of the board.
    ///
    /// Shows "Added N Tags", and when they are the account's first Tags on a board and the board is private, the
    /// "Share with friends?" prompt (Q6).
    ///
    /// - Parameter picked: The picked Tags, in the order to add them.
    func add(_ picked: [SavedTag]) async {
        guard !picked.isEmpty else { return }
        let previousCount = summary.tagCount
        let productIDs = picked.map(\.productID)
        changes.willChange(productIDs)
        defer { changes.didChange(productIDs) }
        do {
            let added = try await backend.addTags(picked.map(\.id), to: summary.id)
            toast = .success(added == 1 ? "Added 1 Tag" : "Added \(added) Tags")
            await load()
            let boardID = summary.id
            let backend = backend
            offersShare = await sharePrompt.offer(for: board, previousCount: previousCount) {
                try await backend.boards(sort: .recent).contains { $0.id != boardID && $0.tagCount > 0 }
            }
        } catch BoardsError.boardFull {
            toast = .failure("A board holds up to 200 Tags")
        } catch BoardsError.notFound {
            phase = .gone
        } catch {
            toast = .failure("Couldn't add Tags — try again")
        }
    }

    private func refreshCover() async {
        guard let contents = try? await backend.board(summary.id) else { return }
        summary.cover = contents.board.cover
    }
}

/// Hooks Profile uses to tell the save sheet that Tags are joining or leaving a board, at the start and the end.
struct TagBoardChanges {
    /// Told the products as the change starts: their boards are unknown until it ends.
    let willChange: ([String]) -> Void
    /// Told the products when the change ends, whether it succeeded or not.
    let didChange: ([String]) -> Void

    /// Hooks that do nothing, for screens without a save sheet.
    static let ignored = TagBoardChanges(willChange: { _ in }, didChange: { _ in })
}
