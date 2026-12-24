import APIClient
import Foundation
import Observation

/// One of the viewer's boards: its Tags in board order, view and edit modes, who can see it, and adding,
/// removing and reordering Tags.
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

    /// How many times a reorder is sent before the failure toast shows.
    static let reorderAttempts = 3

    private(set) var board: BoardSummary
    private(set) var items: [BoardItem] = []
    private(set) var phase: Phase = .loading
    /// Edit mode: drag to reorder, ✕ removes from this board.
    var isEditing = false
    var toast: ProfileToast?
    /// Whether the one-time "Share with friends?" prompt is up.
    var offersShare = false

    @ObservationIgnored private let backend: any BoardsBackend
    @ObservationIgnored private let sharePrompt: SharePrompt
    @ObservationIgnored private let retryDelay: Duration

    /// - Parameters:
    ///   - board: The board as Profile last saw it, shown in the header while its Tags load.
    ///   - backend: The boards API.
    ///   - sharePrompt: Records the one-time "Share with friends?" prompt.
    ///   - retryDelay: The wait between reorder attempts.
    init(board: BoardSummary, backend: any BoardsBackend, sharePrompt: SharePrompt = SharePrompt(), retryDelay: Duration = .seconds(1)) {
        self.board = board
        self.backend = backend
        self.sharePrompt = sharePrompt
        self.retryDelay = retryDelay
    }

    /// The line under the board's name: `editing`, `private` or `friends can see`.
    var headerSubtitle: String {
        isEditing ? "editing" : board.visibility.headerLabel
    }

    /// The hint above the grid: the Tag count, or how to edit in edit mode.
    var hint: String {
        isEditing ? "Drag to reorder · ✕ removes from this board" : board.countLabel
    }

    /// Fetches the board's Tags, keeping the ones on screen while it refreshes.
    func load() async {
        if phase == .failed { phase = .loading }
        do {
            let contents = try await backend.board(board.id)
            guard !Task.isCancelled else { return }
            board = contents.board
            items = contents.items
            phase = .loaded
        } catch BoardsError.notFound {
            phase = .gone
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if items.isEmpty { phase = .failed }
        }
    }

    /// Switches the board between private and friends-visible, at once, then saves it.
    ///
    /// Shows the visibility toast; on failure the board goes back and a failure toast shows.
    func toggleVisibility() async {
        let previous = board.visibility
        let visibility = previous.toggled
        board.visibility = visibility
        toast = .success(visibility.toast(boardName: board.name))
        do {
            _ = try await backend.setVisibility(visibility, of: board.id)
            Analytics.capture(.boardVisibilityChanged, properties: ["visibility": visibility.rawValue])
        } catch BoardsError.notFound {
            phase = .gone
        } catch {
            board.visibility = previous
            toast = .failure("Couldn't change who can see \(board.name) — try again")
        }
    }

    /// Moves a dragged Tag to where another Tag is, at once, then saves the move.
    ///
    /// Dragged forward, it lands right after the target; dragged back, right before it. A failed save is retried,
    /// keeping the new order on screen, and the failure toast shows only after ``reorderAttempts`` tries.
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
        let after = target > 0 ? items[target - 1].id : nil
        for attempt in 1...Self.reorderAttempts {
            do {
                try await backend.moveTag(tagID, on: board.id, after: after)
                return
            } catch {
                guard attempt < Self.reorderAttempts else { break }
                try? await Task.sleep(for: retryDelay)
            }
        }
        toast = .failure("Couldn't save the new order — try again")
    }

    /// Takes a Tag off this board, at once, then saves it. It stays in Tags.
    ///
    /// On failure the Tag goes back where it was and a failure toast shows.
    ///
    /// - Parameter tagID: The Tag to remove.
    func remove(_ tagID: String) async {
        guard let index = items.firstIndex(where: { $0.id == tagID }) else { return }
        let removed = items.remove(at: index)
        board.tagCount -= 1
        do {
            try await backend.removeTag(tagID, from: board.id)
            await refreshCover()
        } catch {
            items.insert(removed, at: min(index, items.count))
            board.tagCount += 1
            toast = .failure("Couldn't remove \(removed.product.title) — try again")
        }
    }

    /// Adds Tags from the Add Tags picker to the end of the board.
    ///
    /// Shows "Added N Tags", and the first time a private board gets its first Tags, the "Share with friends?" prompt.
    ///
    /// - Parameter tagIDs: The picked Tags, in the order to add them.
    func add(_ tagIDs: [String]) async {
        guard !tagIDs.isEmpty else { return }
        let previousCount = board.tagCount
        do {
            let added = try await backend.addTags(tagIDs, to: board.id)
            toast = .success(added == 1 ? "Added 1 Tag" : "Added \(added) Tags")
            await load()
            offersShare = sharePrompt.offer(for: board, previousCount: previousCount)
        } catch BoardsError.boardFull {
            toast = .failure("A board holds up to 200 Tags")
        } catch {
            toast = .failure("Couldn't add Tags — try again")
        }
    }

    private func refreshCover() async {
        guard let contents = try? await backend.board(board.id) else { return }
        board = contents.board
    }
}
