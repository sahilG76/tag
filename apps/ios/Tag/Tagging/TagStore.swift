import Foundation
import Observation

/// The app-wide tagged state: which products the viewer has tagged, the save sheet that is open, and the toast on screen.
///
/// Every change is optimistic. The Tag button turns lavender at once, the call runs in the background, and a failure
/// puts the product back as it was with a red-dot toast and Retry. The same product shows the same state on every screen.
@MainActor
@Observable
final class TagStore {
    /// The save sheet for one product.
    struct SheetRequest: Identifiable, Equatable {
        /// `new`: the product was just tagged and the sheet picks its boards. `edit`: it was tagged already, and the sheet
        /// changes its boards or removes it.
        enum Mode: Equatable {
            case new
            case edit
        }

        let product: ProductCard
        let source: TagSource
        let mode: Mode

        var id: String { product.id }
    }

    /// A short message above the tab bar: olive dot for success, red dot with Retry for a failure.
    struct Toast: Identifiable, Equatable {
        enum Kind: Equatable {
            case success
            case failure
        }

        let id = UUID()
        let message: String
        let kind: Kind
        let retry: (() -> Void)?

        static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }
    }

    /// Where the save sheet is in loading the viewer's boards.
    enum BoardsPhase: Equatable {
        case loading
        case loaded([BoardChoice])
        case failed
    }

    private struct Entry {
        var tagged: Bool
        var tagID: String?
        var boardIDs: [String]?
        var revision = 0
    }

    /// The failure toast's message.
    static let failureMessage = "Couldn't save — try again"
    /// The toast after removing a Tag.
    static let removedMessage = "Removed from your Tags"
    /// The toast after Skip.
    static let skippedMessage = "Saved to your Tags · private"

    /// The open save sheet, if any.
    var sheet: SheetRequest?
    private(set) var toast: Toast?
    private(set) var boardsPhase: BoardsPhase = .loading

    @ObservationIgnored private let backend: any TaggingBackend
    @ObservationIgnored private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]

    private static let lastBoardsKey = "tagging.lastBoardIDs"

    /// - Parameters:
    ///   - backend: Makes the Tag and board calls.
    ///   - defaults: Where the last used boards are remembered.
    init(backend: any TaggingBackend, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.defaults = defaults
    }

    // MARK: - Reading state

    /// Whether a product shows as tagged: this session's latest change, or what the API said when it was loaded.
    ///
    /// - Parameter product: The product.
    func isTagged(_ product: ProductCard) -> Bool {
        entries[product.id]?.tagged ?? product.tagged
    }

    /// The id of the viewer's saved Tag of a product, once the API has confirmed it in this session.
    ///
    /// - Parameter productID: The product.
    func savedTagID(for productID: String) -> String? {
        guard let entry = entries[productID], entry.tagged else { return nil }
        return entry.tagID
    }

    /// The boards a product's Tag is on, when this session knows them.
    ///
    /// - Parameter productID: The product.
    func boardIDs(for productID: String) -> [String]? {
        entries[productID]?.boardIDs
    }

    /// The boards the last save used, which the save sheet checks for a new Tag.
    var lastUsedBoardIDs: [String] {
        defaults.stringArray(forKey: Self.lastBoardsKey) ?? []
    }

    // MARK: - The Tag button

    /// Handles a tap on a product's Tag button.
    ///
    /// Untagged, the product turns tagged at once and the save sheet opens to pick its boards. Tagged, the sheet reopens
    /// to change its boards or remove it. An unavailable product that isn't tagged does nothing.
    ///
    /// - Parameters:
    ///   - product: The product.
    ///   - source: Where the button is.
    func tapTagButton(_ product: ProductCard, source: TagSource) {
        if isTagged(product) {
            sheet = SheetRequest(product: product, source: source, mode: .edit)
        } else {
            guard product.available else { return }
            update(product.id) { $0.tagged = true }
            sheet = SheetRequest(product: product, source: source, mode: .new)
        }
    }

    /// Closes the sheet without saving: tap outside or swipe down. A new Tag goes back to untagged.
    func cancelSheet() {
        guard let request = sheet else { return }
        sheet = nil
        if request.mode == .new {
            update(request.product.id) { $0.tagged = false }
        }
    }

    // MARK: - The save sheet

    /// Loads the viewer's boards for the save sheet, keeping a loaded list on screen while it refreshes.
    func loadBoards() async {
        if case .failed = boardsPhase { boardsPhase = .loading }
        do {
            boardsPhase = .loaded(try await backend.boards())
        } catch {
            guard !Task.isCancelled else { return }
            if case .loaded = boardsPhase { return }
            boardsPhase = .failed
        }
    }

    /// Finds the boards an already tagged product is on, for the sheet to check them.
    ///
    /// - Parameter productID: The product.
    func loadSavedTag(productID: String) async {
        guard entries[productID]?.boardIDs == nil else { return }
        guard let tag = try? await backend.savedTag(productID: productID) else { return }
        guard entries[productID]?.boardIDs == nil else { return }
        update(productID, bump: false) {
            $0.tagID = tag.id
            $0.boardIDs = tag.boardIDs
        }
    }

    /// Saves the open sheet's Tag onto the picked boards, or into Tags only when none are picked (Skip).
    ///
    /// - Parameter boards: The picked boards.
    func save(to boards: [BoardChoice]) {
        guard let request = sheet else { return }
        sheet = nil
        run(request, boardIDs: boards.map(\.id), message: Self.savedMessage(boards: boards.map(\.name), newBoard: false)) {
            nil
        }
    }

    /// Creates a private board and saves the open sheet's Tag onto it and the other picked boards.
    ///
    /// - Parameters:
    ///   - name: The new board's name.
    ///   - boards: The other picked boards.
    func saveToNewBoard(named name: String, with boards: [BoardChoice]) {
        guard let request = sheet else { return }
        sheet = nil
        let backend = backend
        var created: BoardChoice?
        let message = Self.savedMessage(boards: boards.map(\.name) + [name], newBoard: true)
        run(request, boardIDs: boards.map(\.id), message: message) { [weak self] in
            if let created { return created.id }
            let board = try await backend.createBoard(name: name)
            created = board
            self?.boardCreated(board)
            return board.id
        }
    }

    /// Removes the open sheet's Tag from Tags and every board.
    func removeTag() {
        guard let request = sheet else { return }
        sheet = nil
        remove(request)
    }

    /// Hides a toast, unless a newer one replaced it.
    ///
    /// - Parameter toast: The toast to hide.
    func dismissToast(_ toast: Toast) {
        if self.toast == toast { self.toast = nil }
    }

    /// The success toast after a save.
    ///
    /// - Parameters:
    ///   - boards: The names of the boards it was saved to; empty for Skip.
    ///   - newBoard: Whether the last of `boards` was just created.
    /// - Returns: e.g. `Tagged to Summer linen`, `Tagged to 2 boards` or `Saved to your Tags · private`.
    static func savedMessage(boards: [String], newBoard: Bool) -> String {
        switch boards.count {
        case 0: skippedMessage
        case 1 where newBoard: "Tagged to \(boards[0]) (new, private)"
        case 1: "Tagged to \(boards[0])"
        default: "Tagged to \(boards.count) boards"
        }
    }

    // MARK: - Calls

    private func run(
        _ request: SheetRequest,
        boardIDs: [String],
        message: String,
        newBoard: @escaping @MainActor () async throws -> String?
    ) {
        let productID = request.product.id
        let previous = entries[productID]
        let wasSaved = request.mode == .edit
        let revision = update(productID) { $0.tagged = true }
        let backend = backend
        let knownTagID = entries[productID]?.tagID
        Task {
            do {
                var ids = boardIDs
                if let boardID = try await newBoard() { ids.append(boardID) }
                update(productID, bump: false) { $0.boardIDs = ids }
                let tag = if let knownTagID {
                    try await backend.setBoards(tagID: knownTagID, boardIDs: ids)
                } else {
                    try await backend.tag(productID: productID, boardIDs: ids, source: request.source)
                }
                guard entries[productID]?.revision == revision else { return }
                update(productID, bump: false) {
                    $0.tagID = tag.id
                    $0.boardIDs = tag.boardIDs
                }
                if !ids.isEmpty { defaults.set(ids, forKey: Self.lastBoardsKey) }
                if !wasSaved {
                    Analytics.capture(.tagSaved, properties: ["source": request.source.rawValue, "boards": ids.count])
                }
                show(Toast(message: message, kind: .success, retry: nil))
            } catch {
                guard entries[productID]?.revision == revision else { return }
                restore(productID, to: previous, tagged: wasSaved)
                show(Toast(message: Self.failureMessage, kind: .failure) { [weak self] in
                    self?.run(request, boardIDs: boardIDs, message: message, newBoard: newBoard)
                })
            }
        }
    }

    private func remove(_ request: SheetRequest) {
        let productID = request.product.id
        let previous = entries[productID]
        let revision = update(productID) { $0.tagged = false }
        let backend = backend
        let knownTagID = previous?.tagID
        Task {
            do {
                var tagID = knownTagID
                if tagID == nil { tagID = try await backend.savedTag(productID: productID)?.id }
                if let tagID { try await backend.removeTag(tagID: tagID) }
                guard entries[productID]?.revision == revision else { return }
                update(productID, bump: false) {
                    $0.tagID = nil
                    $0.boardIDs = nil
                }
                Analytics.capture(.tagRemoved, properties: ["source": request.source.rawValue])
                show(Toast(message: Self.removedMessage, kind: .success, retry: nil))
            } catch {
                guard entries[productID]?.revision == revision else { return }
                restore(productID, to: previous, tagged: true)
                show(Toast(message: Self.failureMessage, kind: .failure) { [weak self] in
                    self?.remove(request)
                })
            }
        }
    }

    private func boardCreated(_ board: BoardChoice) {
        if case .loaded(let boards) = boardsPhase {
            boardsPhase = .loaded([board] + boards)
        }
    }

    private func restore(_ productID: String, to previous: Entry?, tagged: Bool) {
        update(productID) {
            $0.tagged = tagged
            $0.tagID = previous?.tagID
            $0.boardIDs = previous?.boardIDs
        }
    }

    private func show(_ toast: Toast) {
        self.toast = toast
    }

    @discardableResult
    private func update(_ productID: String, bump: Bool = true, _ change: (inout Entry) -> Void) -> Int {
        var entry = entries[productID] ?? Entry(tagged: false)
        change(&entry)
        if bump { entry.revision += 1 }
        entries[productID] = entry
        return entry.revision
    }
}
