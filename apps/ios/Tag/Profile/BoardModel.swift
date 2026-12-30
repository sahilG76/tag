import APIClient
import Foundation
import Observation

/// One of the viewer's boards: its Tags in board order, view and edit modes, who can see it, renaming it,
/// and adding, removing and reordering Tags.
///
/// Every change shows at once. The name and visibility each go through the board's one writer in ``BoardsModel``, shared
/// with its card and the save sheet's prompt. Tag moves are queued, and each is placed after the nearest Tag above it that isn't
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

    private(set) var items: [BoardItem] = []
    private(set) var phase: Phase = .loading
    /// Edit mode: drag to reorder, ✕ removes from this board.
    private(set) var isEditing = false
    /// The name being typed in edit mode, or `nil` while the name isn't being changed.
    private(set) var nameDraft: String?
    var toast: TagStore.Toast?
    /// Whether the one-time "Share with friends?" prompt is up.
    var offersShare = false

    private var summary: BoardSummary
    private let name: LatestWrite<String>
    private let visibility: LatestWrite<BoardVisibility>

    @ObservationIgnored private let boards: BoardsModel
    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let sharePrompt: SharePrompt
    @ObservationIgnored private let changes: TagBoardChanges
    @ObservationIgnored private let retryDelay: Duration
    @ObservationIgnored private var itemsVersion = 0
    @ObservationIgnored private var itemWritesInFlight = 0
    @ObservationIgnored private var reloadWhenIdle = false
    @ObservationIgnored private var moveQueue: [Move] = []
    @ObservationIgnored private var held: Move?
    @ObservationIgnored private var sendingMoves = false

    /// - Parameters:
    ///   - board: The board as Profile last saw it, shown in the header while its Tags load.
    ///   - boards: The viewer's boards, which own the board's name and visibility writers.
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
        name = boards.nameWriter(for: board)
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
        shown.name = name.current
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

    // MARK: - Editing

    /// Whether edit mode can end: never while the name being typed is empty.
    var canFinishEditing: Bool {
        nameDraft.map { !Self.trimmed($0).isEmpty } ?? true
    }

    /// Enters edit mode.
    func startEditing() {
        isEditing = true
    }

    /// Leaves edit mode and saves the name being typed. Does nothing while that name is empty.
    func finishEditing() async {
        guard canFinishEditing else { return }
        isEditing = false
        await saveName()
    }

    /// Takes the name exactly as typed; ``fitName(after:)`` then makes it one a board can have.
    ///
    /// - Parameter text: The name field's text.
    func typeName(_ text: String) {
        guard isEditing, text != board.name || nameDraft != nil else { return }
        nameDraft = text
    }

    /// Cuts the name being typed to the longest a board name may be, with line breaks as spaces. A line break typed on
    /// its own is the Return key, and is taken back out.
    ///
    /// It runs after the field shows what was typed, so the field shows the change too.
    ///
    /// - Parameter previous: The name being typed before the last change, or `nil` when that change was the first.
    /// - Returns: Whether the last change was the Return key.
    func fitName(after previous: String?) -> Bool {
        guard let typed = nameDraft else { return false }
        let before = previous ?? board.name
        let isReturn = typed != before && typed.filter { !$0.isNewline } == before
        let fitted = isReturn ? before : Self.fitted(typed)
        if fitted != typed { nameDraft = fitted }
        return isReturn
    }

    /// Shows the typed name at once, then saves it.
    ///
    /// An empty or unchanged name saves nothing and the board keeps its name. A failed save brings the old name back
    /// with a toast.
    func saveName() async {
        guard let draft = nameDraft else { return }
        nameDraft = nil
        let typed = Self.trimmed(Self.fitted(draft))
        guard !typed.isEmpty else { return }
        await boards.rename(board, to: typed)
    }

    private static func fitted(_ name: String) -> String {
        NameBoardSheet.limited(name.replacing(/\R/, with: " "))
    }

    private static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Loading

    /// Fetches the board and its Tags.
    ///
    /// A failed refresh keeps whatever had loaded. Tags, name and visibility changed while the fetch was out keep
    /// their new values.
    ///
    /// - Parameter quietly: Whether to skip the toast when a board already showing can't be refreshed.
    func load(quietly: Bool = true) async {
        if phase == .failed { phase = .loading }
        let startItems = itemsVersion
        let startName = name.version
        let startVisibility = visibility.version
        let idleAtStart = itemWritesInFlight == 0
        do {
            let contents = try await backend.board(summary.id)
            guard !Task.isCancelled else { return }
            name.applyRead(contents.board.name, startedAt: startName)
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
            if phase != .loaded {
                phase = .failed
            } else if !quietly {
                toast = .failure("Couldn't refresh this board — try again")
            }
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

    /// Where a Tag was before it moved, to put it back if the move can't be saved.
    private struct Move {
        let tagID: String
        let previousNeighbor: String?
        let previousIndex: Int
    }

    /// Picks a Tag up to drag it. Until ``drop()`` or ``cancelDrag()``, nothing is saved and a refresh waits.
    ///
    /// - Parameter tagID: The Tag to drag.
    /// - Returns: Whether it was picked up: it is on the board and no other Tag is being dragged.
    @discardableResult
    func pickUp(_ tagID: String) -> Bool {
        guard held == nil, let index = items.firstIndex(where: { $0.id == tagID }) else { return false }
        held = Move(tagID: tagID, previousNeighbor: index > 0 ? items[index - 1].id : nil, previousIndex: index)
        itemWritesInFlight += 1
        return true
    }

    /// Moves the picked up Tag to where another Tag is, on screen only.
    ///
    /// Dragged forward, it lands right after the target; dragged back, right before it.
    ///
    /// - Parameter targetID: The Tag it was dragged over.
    func drag(onto targetID: String) {
        guard let held, held.tagID != targetID,
              let from = items.firstIndex(where: { $0.id == held.tagID }),
              let target = items.firstIndex(where: { $0.id == targetID }) else { return }
        items.insert(items.remove(at: from), at: target)
        itemsVersion += 1
    }

    /// Drops the picked up Tag where it is now, then saves the move if it went anywhere.
    ///
    /// Moves are sent one at a time while nothing is picked up, each placed after the nearest Tag above it that isn't
    /// itself waiting to move. A failed move is retried unless a later move of the same Tag replaced it. After ``BoardsModel/moveAttempts`` tries the Tag
    /// goes back where it was, a failure toast shows, and the board is read again.
    func drop() async {
        guard let held else { return }
        self.held = nil
        if let index = items.firstIndex(where: { $0.id == held.tagID }), index != held.previousIndex {
            moveQueue.removeAll { $0.tagID == held.tagID }
            moveQueue.append(held)
        }
        await sendMoves()
        await finishItemWrite()
    }

    /// Puts the picked up Tag back where it was, when the drag is interrupted.
    func cancelDrag() async {
        guard let held else { return }
        self.held = nil
        putBack(held)
        await sendMoves()
        await finishItemWrite()
    }

    /// Moves a Tag to where another Tag is, at once, then saves the move, as dragging it there does.
    ///
    /// - Parameters:
    ///   - tagID: The Tag to move.
    ///   - targetID: The Tag whose place it takes.
    func move(_ tagID: String, onto targetID: String) async {
        guard pickUp(tagID) else { return }
        drag(onto: targetID)
        await drop()
    }

    private func putBack(_ move: Move) {
        guard let from = items.firstIndex(where: { $0.id == move.tagID }) else { return }
        let item = items.remove(at: from)
        let afterNeighbor = move.previousNeighbor.flatMap { id in items.firstIndex { $0.id == id } }.map { $0 + 1 }
        items.insert(item, at: afterNeighbor ?? min(move.previousIndex, items.count))
        itemsVersion += 1
    }

    private func sendMoves() async {
        guard !sendingMoves else { return }
        sendingMoves = true
        itemWritesInFlight += 1
        while held == nil, !moveQueue.isEmpty {
            let move = moveQueue.removeFirst()
            for attempt in 1...BoardsModel.moveAttempts {
                guard items.contains(where: { $0.id == move.tagID }) else { break }
                guard held == nil else {
                    moveQueue.insert(move, at: 0)
                    break
                }
                let waiting = Set(moveQueue.map(\.tagID))
                let after = BoardsModel.settledNeighbor(before: move.tagID, in: items.map(\.id), skipping: waiting)
                do {
                    try await backend.moveTag(move.tagID, on: summary.id, after: after)
                    break
                } catch BoardsError.notFound {
                    break
                } catch {
                    guard !moveQueue.contains(where: { $0.tagID == move.tagID }), !boards.wasDeleted(summary.id) else { break }
                    guard attempt < BoardsModel.moveAttempts else {
                        putBack(move)
                        reloadWhenIdle = true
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
        moveQueue.removeAll { $0.tagID == tagID }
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
