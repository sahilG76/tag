import Foundation
import Observation

/// The app-wide tagged state: which products the viewer has tagged, the save sheet that is open, and the toasts to show.
///
/// Every change is optimistic. The Tag button turns lavender at once and the call runs in the background. For each
/// product the store keeps what the API last confirmed apart from what is still on its way, and runs that product's
/// calls one after another. A failure drops the calls queued behind it, puts the product back to its confirmed state,
/// and shows a red-dot toast with Retry. The same product shows the same state on every screen.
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

    /// What the API last said about the viewer's Tag of a product.
    private struct Confirmed {
        var tagged: Bool
        var tagID: String?
        var boardIDs: [String]?
    }

    /// Where a product will be once its queued calls succeed.
    private struct Intent {
        var tagged: Bool
        var boardIDs: [String]?
    }

    private struct Entry {
        var confirmed: Confirmed?
        var intent: Intent?
        var sheetOverride: Bool?
        var queued = 0
        var generation = 0
        var tail: Task<Void, Never>?
    }

    /// The failure toast's message.
    static let failureMessage = "Couldn't save — try again"
    /// The toast after removing a Tag.
    static let removedMessage = "Removed from your Tags"
    /// The toast after Skip.
    static let skippedMessage = "Saved to your Tags · private"
    /// The most toasts kept waiting; the oldest successes go first.
    static let toastLimit = 4

    /// The open save sheet, if any.
    var sheet: SheetRequest?
    private(set) var toasts: [Toast] = []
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

    /// The toast on screen: the first waiting failure, else the oldest waiting success.
    var toast: Toast? { toasts.first }

    /// Whether a product shows as tagged: the open sheet's choice, then where its queued calls are headed, then what the
    /// API confirmed in this session, then what the API said when the product was loaded.
    ///
    /// - Parameter product: The product.
    func isTagged(_ product: ProductCard) -> Bool {
        let entry = entries[product.id]
        return entry?.sheetOverride ?? entry?.intent?.tagged ?? entry?.confirmed?.tagged ?? product.tagged
    }

    /// The id of the viewer's saved Tag of a product, once the API has confirmed it in this session.
    ///
    /// - Parameter productID: The product.
    func savedTagID(for productID: String) -> String? {
        guard let confirmed = entries[productID]?.confirmed, confirmed.tagged else { return nil }
        return confirmed.tagID
    }

    /// The boards a product's Tag is on or headed for, when this session knows them.
    ///
    /// - Parameter productID: The product.
    func boardIDs(for productID: String) -> [String]? {
        guard let entry = entries[productID] else { return nil }
        if let intent = entry.intent { return intent.tagged ? intent.boardIDs : nil }
        guard let confirmed = entry.confirmed, confirmed.tagged else { return nil }
        return confirmed.boardIDs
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
            entries[product.id, default: Entry()].sheetOverride = true
            sheet = SheetRequest(product: product, source: source, mode: .new)
        }
    }

    /// Closes the sheet without saving: tap outside or swipe down. A new Tag goes back to untagged.
    func cancelSheet() {
        guard let request = sheet else { return }
        sheet = nil
        entries[request.product.id]?.sheetOverride = nil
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

    /// Finds the boards an already tagged product is on, so the sheet can check them. Does nothing when they are known.
    ///
    /// - Parameter productID: The product.
    /// - Throws: When the API can't be reached; the sheet shows it with Retry.
    func loadSavedTag(productID: String) async throws {
        guard boardIDs(for: productID) == nil else { return }
        let tag = try await backend.savedTag(productID: productID)
        guard boardIDs(for: productID) == nil else { return }
        entries[productID, default: Entry()].confirmed = Confirmed(
            tagged: tag != nil, tagID: tag?.id, boardIDs: tag?.boardIDs ?? []
        )
    }

    /// Saves the open sheet's Tag onto the picked boards, or into Tags only when none are picked (Skip).
    ///
    /// - Parameter boards: The picked boards.
    func save(to boards: [BoardChoice]) {
        guard let request = close() else { return }
        let message = Self.savedMessage(boards: boards.map(\.name), newBoard: false)
        enqueueSave(request, boardIDs: boards.map(\.id), message: message) { nil }
    }

    /// Creates a private board and saves the open sheet's Tag onto it and the other picked boards.
    ///
    /// - Parameters:
    ///   - name: The new board's name.
    ///   - boards: The other picked boards.
    func saveToNewBoard(named name: String, with boards: [BoardChoice]) {
        guard let request = close() else { return }
        let backend = backend
        var created: BoardChoice?
        let message = Self.savedMessage(boards: boards.map(\.name) + [name], newBoard: true)
        enqueueSave(request, boardIDs: boards.map(\.id), message: message) { [weak self] in
            if let created { return created.id }
            let board = try await backend.createBoard(name: name)
            created = board
            self?.boardCreated(board)
            return board.id
        }
    }

    /// Removes the open sheet's Tag from Tags and every board.
    func removeTag() {
        guard let request = close() else { return }
        enqueueRemove(request)
    }

    /// Hides a toast, showing the next one waiting.
    ///
    /// - Parameter toast: The toast to hide.
    func dismissToast(_ toast: Toast) {
        toasts.removeAll { $0 == toast }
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

    private func close() -> SheetRequest? {
        guard let request = sheet else { return nil }
        sheet = nil
        entries[request.product.id]?.sheetOverride = nil
        return request
    }

    private func enqueueSave(
        _ request: SheetRequest,
        boardIDs: [String],
        message: String,
        newBoard: @escaping @MainActor () async throws -> String?
    ) {
        let productID = request.product.id
        let backend = backend
        enqueue(productID, intent: Intent(tagged: true, boardIDs: boardIDs)) { [weak self] in
            var ids = boardIDs
            if let boardID = try await newBoard() { ids.append(boardID) }
            let tagID = self?.entries[productID]?.confirmed?.tagID
            let tag: SavedTag
            if let tagID {
                do {
                    tag = try await backend.setBoards(tagID: tagID, boardIDs: ids)
                } catch TaggingError.tagNotFound {
                    self?.entries[productID]?.confirmed?.tagID = nil
                    tag = try await backend.tag(productID: productID, boardIDs: ids, source: request.source)
                }
            } else {
                tag = try await backend.tag(productID: productID, boardIDs: ids, source: request.source)
            }
            guard let self else { return }
            entries[productID]?.confirmed = Confirmed(tagged: true, tagID: tag.id, boardIDs: tag.boardIDs)
            if !ids.isEmpty { defaults.set(ids, forKey: Self.lastBoardsKey) }
            if request.mode == .new {
                Analytics.capture(.tagSaved, properties: ["source": request.source.rawValue, "boards": ids.count])
            }
            show(Toast(message: message, kind: .success, retry: nil))
        } retry: { [weak self] in
            self?.enqueueSave(request, boardIDs: boardIDs, message: message, newBoard: newBoard)
        }
    }

    private func enqueueRemove(_ request: SheetRequest) {
        let productID = request.product.id
        let backend = backend
        enqueue(productID, intent: Intent(tagged: false)) { [weak self] in
            var tagID = self?.entries[productID]?.confirmed?.tagID
            if tagID == nil { tagID = try await backend.savedTag(productID: productID)?.id }
            if let tagID { try await backend.removeTag(tagID: tagID) }
            guard let self else { return }
            entries[productID]?.confirmed = Confirmed(tagged: false)
            Analytics.capture(.tagRemoved, properties: ["source": request.source.rawValue])
            show(Toast(message: Self.removedMessage, kind: .success, retry: nil))
        } retry: { [weak self] in
            self?.enqueueRemove(request)
        }
    }

    /// Runs `call` after every call already queued for the product, then the next.
    ///
    /// A failure clears the intent so the product shows its confirmed state, drops the calls queued behind it, and
    /// shows a failure toast whose Retry queues the call again.
    private func enqueue(
        _ productID: String,
        intent: Intent,
        call: @escaping @MainActor () async throws -> Void,
        retry: @escaping @MainActor () -> Void
    ) {
        var entry = entries[productID, default: Entry()]
        let generation = entry.generation
        let previous = entry.tail
        entry.intent = intent
        entry.queued += 1
        entry.tail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if entries[productID]?.generation == generation {
                do {
                    try await call()
                } catch {
                    entries[productID]?.generation += 1
                    entries[productID]?.intent = nil
                    show(Toast(message: Self.failureMessage, kind: .failure, retry: retry))
                }
            }
            entries[productID]?.queued -= 1
            if entries[productID]?.queued == 0 { entries[productID]?.intent = nil }
        }
        entries[productID] = entry
    }

    private func boardCreated(_ board: BoardChoice) {
        Analytics.capture(.boardCreated, properties: ["source": "save_sheet"])
        if case .loaded(let boards) = boardsPhase {
            boardsPhase = .loaded([board] + boards)
        }
    }

    private func show(_ toast: Toast) {
        switch toast.kind {
        case .failure:
            let index = toasts.firstIndex { $0.kind == .success } ?? toasts.endIndex
            toasts.insert(toast, at: index)
        case .success:
            toasts.append(toast)
        }
        while toasts.count > Self.toastLimit, let oldest = toasts.firstIndex(where: { $0.kind == .success }) {
            toasts.remove(at: oldest)
        }
    }
}
