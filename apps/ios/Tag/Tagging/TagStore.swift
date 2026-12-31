import Foundation
import Observation

/// The app-wide tagged state: which products the viewer has tagged, the save sheet that is open, and the toasts to show.
///
/// Every change is optimistic. The Tag button turns lavender at once and the call runs in the background. For each
/// product the store keeps what the API last confirmed apart from what is still on its way, and runs that product's
/// calls one after another. A failure drops the calls queued behind it, puts the product back to its confirmed state,
/// and shows a red-dot toast with Retry. The same product shows the same state on every screen.
///
/// The save sheet lists the app-wide ``BoardsModel``, so Profile and the sheet see one boards list. Each confirmed
/// save or removal bumps ``revision`` so Profile's screens refresh. Profile reports its own Tag changes through
/// ``boardsWillChange(forProducts:)`` and ``boardsDidChange(forProducts:)``: from the start of such a change until the
/// sheet fetches them again, a product's boards are unknown, so the sheet never saves a board list that may be old.
/// A save that waited, or is retried, while one of its boards was deleted leaves that board out.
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

            /// Whether the sheet offers Skip. On a saved Tag, Skip would take it off its boards.
            var canSkip: Bool { self == .new }

            /// Whether Save works with these boards checked: a saved Tag may leave all its boards, a new one skips instead.
            ///
            /// - Parameter picked: The checked boards.
            func canSave(to picked: [BoardSummary]) -> Bool { self == .edit || !picked.isEmpty }
        }

        let product: ProductCard
        let source: TagSource
        let mode: Mode

        var id: String { product.id }
    }

    /// A short message above the tab bar: olive dot for success, with Undo when it can be undone, red dot with Retry for a failure.
    struct Toast: Identifiable, Equatable {
        enum Kind: Equatable {
            case success
            case failure
        }

        let id = UUID()
        let message: String
        let kind: Kind
        let retry: (() -> Void)?
        /// Takes back what the toast reports, from its Undo button.
        var undo: (() -> Void)?

        static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }
    }

    /// Where the save sheet is in loading the viewer's boards.
    enum BoardsPhase: Equatable {
        case loading
        case loaded([BoardSummary])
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
        var awaitingBoards = false
        var tail: Task<Void, Never>?
    }

    /// The failure toast's message.
    static let failureMessage = "Couldn't save — try again"
    /// The toast after removing a Tag.
    static let removedMessage = "Removed from your Tags"
    /// The toast after saving to no boards.
    static let skippedMessage = "Saved to your Tags · private"
    /// The most Tags the API lets a board hold.
    static let boardTagLimit = 200
    /// The longest board name the full-board toast shows whole, so it fits at every standard text size.
    static let fullNameLimit = 20
    /// The most toasts kept waiting; the oldest successes go first.
    static let toastLimit = 4

    /// The open save sheet, if any.
    var sheet: SheetRequest?
    private(set) var toasts: [Toast] = []
    /// Goes up each time a save or removal is confirmed, so screens showing Tags and boards refresh.
    private(set) var revision = 0
    /// The board to offer "Share with friends?" for, after a save put the account's first Tag on it (Q6).
    var shareOffer: BoardSummary?

    /// The viewer's boards, shared with Profile.
    let boards: BoardsModel

    /// Told each product whose Tag was just saved.
    @ObservationIgnored var onSaved: (_ productID: String) -> Void = { _ in }

    @ObservationIgnored private let backend: any TaggingBackend
    @ObservationIgnored private let sharePrompt: SharePrompt
    private var entries: [String: Entry] = [:]
    private var boardsVersions: [String: Int] = [:]
    private var boardChangesInFlight: [String: Int] = [:]

    /// - Parameters:
    ///   - backend: Makes the Tag and board calls.
    ///   - boards: The viewer's boards, shared with Profile.
    ///   - sharePrompt: Records the one-time "Share with friends?" prompt for the signed-in account.
    init(backend: any TaggingBackend, boards: BoardsModel, sharePrompt: SharePrompt) {
        self.backend = backend
        self.boards = boards
        self.sharePrompt = sharePrompt
    }

    /// Where the save sheet's boards are: the shared boards list's phase and boards.
    var boardsPhase: BoardsPhase {
        switch boards.phase {
        case .loading: .loading
        case .failed: .failed
        case .loaded: .loaded(boards.boards)
        }
    }

    /// A store on the live API with its own boards list, as the app and previews use it.
    ///
    /// - Parameters:
    ///   - api: The current API environment.
    ///   - accountID: The signed-in account, for the "Share with friends?" prompt; `nil` turns it off.
    static func live(api: APIStore, accountID: String?) -> TagStore {
        TagStore(
            backend: APITaggingBackend(api: api),
            boards: BoardsModel(backend: APIBoardsBackend(client: api.client)),
            sharePrompt: SharePrompt(accountID: accountID)
        )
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
        guard !isBoardsChangePending(for: productID), let entry = entries[productID], !entry.awaitingBoards else { return nil }
        if let intent = entry.intent { return intent.tagged ? intent.boardIDs : nil }
        guard let confirmed = entry.confirmed, confirmed.tagged else { return nil }
        return confirmed.boardIDs
    }

    /// The boards the save sheet opens with checked: none for a new Tag, and a saved Tag's own boards when editing it.
    ///
    /// - Parameters:
    ///   - productID: The product.
    ///   - mode: Whether the sheet is for a new Tag or a saved one.
    /// - Returns: The boards' ids, or `nil` while a saved Tag's boards aren't known.
    func initiallyCheckedBoardIDs(for productID: String, mode: SheetRequest.Mode) -> [String]? {
        switch mode {
        case .new: []
        case .edit: boardIDs(for: productID)
        }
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
        await boards.load()
    }

    /// Goes up whenever what this session knows of a product's boards is thrown away, so an open save sheet sets its
    /// checks again.
    ///
    /// - Parameter productID: The product.
    func boardsVersion(for productID: String) -> Int {
        boardsVersions[productID, default: 0]
    }

    /// Whether Profile is still saving a change to which boards a product's Tag is on.
    ///
    /// - Parameter productID: The product.
    func isBoardsChangePending(for productID: String) -> Bool {
        boardChangesInFlight[productID, default: 0] > 0
    }

    /// Profile started adding Tags to a board or taking them off: their boards are unknown until the change ends.
    ///
    /// - Parameter productIDs: The products whose Tags are joining or leaving a board.
    func boardsWillChange(forProducts productIDs: [String]) {
        for productID in productIDs {
            boardChangesInFlight[productID, default: 0] += 1
            forgetBoards(of: productID)
        }
    }

    /// Profile's change to a board ended, saved or not: the save sheet fetches these products' boards again.
    ///
    /// - Parameter productIDs: The products from ``boardsWillChange(forProducts:)``.
    func boardsDidChange(forProducts productIDs: [String]) {
        for productID in productIDs {
            let remaining = boardChangesInFlight[productID, default: 1] - 1
            boardChangesInFlight[productID] = remaining > 0 ? remaining : nil
            forgetBoards(of: productID)
        }
    }

    private func forgetBoards(of productID: String) {
        boardsVersions[productID, default: 0] += 1
        entries[productID]?.confirmed?.boardIDs = nil
    }

    /// Shows a toast from another screen, such as Profile, in the same place as tagging toasts.
    ///
    /// - Parameter toast: The toast.
    func post(_ toast: Toast) {
        show(toast)
    }

    /// Makes the offered board friends-visible, from the "Share with friends?" prompt.
    func shareOfferedBoard() async {
        guard let board = shareOffer else { return }
        shareOffer = nil
        await boards.setVisibility(.friends, of: boards.boards.first { $0.id == board.id } ?? board)
    }

    /// Finds the boards an already tagged product is on, so the sheet can check them. Does nothing when they are known.
    ///
    /// - Parameter productID: The product.
    /// - Throws: When the API can't be reached; the sheet shows it with Retry.
    func loadSavedTag(productID: String) async throws {
        guard boardIDs(for: productID) == nil, !isBoardsChangePending(for: productID),
              entries[productID]?.awaitingBoards != true else { return }
        let startVersion = boardsVersion(for: productID)
        let tag = try await backend.savedTag(productID: productID)
        guard boardIDs(for: productID) == nil, boardsVersion(for: productID) == startVersion,
              !isBoardsChangePending(for: productID) else { return }
        entries[productID, default: Entry()].confirmed = Confirmed(
            tagged: tag != nil, tagID: tag?.id, boardIDs: tag?.boardIDs ?? []
        )
        if tag == nil, let request = sheet, request.product.id == productID, request.mode == .edit {
            entries[productID]?.sheetOverride = true
            sheet = SheetRequest(product: request.product, source: request.source, mode: .new)
        }
    }

    /// Saves the open sheet's Tag onto the picked boards, or into Tags only when none are picked.
    ///
    /// None picked takes a saved Tag off every board it was on.
    ///
    /// - Parameter boards: The picked boards.
    func save(to boards: [BoardSummary]) {
        guard let request = close() else { return }
        enqueueSave(request, boards: boards) { nil }
    }

    /// Creates a board and saves the open sheet's Tag onto it and the other picked boards.
    ///
    /// - Parameters:
    ///   - name: The new board's name.
    ///   - visibility: Who can see the new board.
    ///   - boards: The other picked boards.
    func saveToNewBoard(named name: String, visibility: BoardVisibility, with boards: [BoardSummary]) {
        guard let request = close() else { return }
        let backend = backend
        var created: BoardSummary?
        enqueueSave(request, boards: boards) { [weak self] in
            if let created { return self?.boards.wasDeleted(created.id) == true ? nil : created }
            let board = try await backend.createBoard(name: name, visibility: visibility)
            created = board
            self?.boardCreated(board)
            return board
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
    ///   - boards: The names of the boards it was saved to; empty for none.
    ///   - newBoard: Who can see the last of `boards`, when it was just created.
    /// - Returns: e.g. `Tagged to Summer linen`, `Tagged to 2 boards` or `Saved to your Tags · private`.
    static func savedMessage(boards: [String], newBoard: BoardVisibility?) -> String {
        switch (boards.count, newBoard) {
        case (0, _): skippedMessage
        case (1, let visibility?): "Tagged to \(boards[0]) (new, \(visibility.headerLabel))"
        case (1, nil): "Tagged to \(boards[0])"
        default: "Tagged to \(boards.count) boards"
        }
    }

    /// The failure toast when a picked board already holds ``boardTagLimit`` Tags.
    ///
    /// - Parameter board: The full board's name, or `nil` when it isn't known.
    /// - Returns: e.g. `Not saved. Summer linen is full (200 Tags).`
    static func boardFullMessage(board: String?) -> String {
        guard let board else { return "Not saved. That board is full (\(boardTagLimit) Tags)." }
        guard board.count > fullNameLimit else { return "Not saved. \(board) is full (\(boardTagLimit) Tags)." }
        let start = board.prefix(fullNameLimit - 1).trimmingCharacters(in: .whitespaces)
        return "Not saved. \(start)… is full (\(boardTagLimit) Tags)."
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
        boards picked: [BoardSummary],
        newBoard: @escaping @MainActor () async throws -> BoardSummary?
    ) {
        let productID = request.product.id
        let backend = backend
        enqueue(productID, intent: Intent(tagged: true, boardIDs: picked.map(\.id))) { [weak self] in
            var startVersion = self?.boardsVersion(for: productID)
            let countsBefore = Dictionary(
                (self?.boards.boards ?? []).map { ($0.id, $0.tagCount) }, uniquingKeysWith: { first, _ in first }
            )
            let created = try await newBoard()
            let remaining = picked.filter { self?.boards.wasDeleted($0.id) != true } + [created].compactMap(\.self)
            let ids = remaining.map(\.id)
            if let created {
                self?.newBoardJoinedSave(created.id, for: productID, boardIDs: ids)
                startVersion = self?.boardsVersion(for: productID)
            }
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
            let current = boardsVersion(for: productID) == startVersion && !isBoardsChangePending(for: productID)
            entries[productID]?.confirmed = Confirmed(tagged: true, tagID: tag.id, boardIDs: current ? tag.boardIDs : nil)
            onSaved(productID)
            if request.mode == .new {
                Analytics.capture(.tagSaved, properties: ["source": request.source.rawValue, "boards": ids.count])
            }
            let message = Self.savedMessage(boards: remaining.map(\.name), newBoard: created?.visibility)
            show(Toast(message: message, kind: .success, retry: nil))
            revision += 1
            await boards.load()
            boardsLoaded(for: productID)
            await offerShare(boardIDs: ids, countsBefore: countsBefore)
        } retry: { [weak self] in
            self?.enqueueSave(request, boards: picked, newBoard: newBoard)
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
            revision += 1
            await boards.load()
        } retry: { [weak self] in
            self?.enqueueRemove(request)
        }
    }

    /// Runs `call` after every call already queued for the product, then the next.
    ///
    /// A failure clears the intent so the product shows its confirmed state, drops the calls queued behind it, and
    /// shows a failure toast whose Retry queues the call again. A full board has no Retry, since it would fail again.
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
                    boardsLoaded(for: productID)
                    show(failureToast(for: error, retry: retry))
                }
            }
            entries[productID]?.queued -= 1
            if entries[productID]?.queued == 0 { entries[productID]?.intent = nil }
        }
        entries[productID] = entry
    }

    private func failureToast(for error: any Error, retry: @escaping @MainActor () -> Void) -> Toast {
        guard case TaggingError.boardFull(let boardID) = error else {
            return Toast(message: Self.failureMessage, kind: .failure, retry: retry)
        }
        return .failure(Self.boardFullMessage(board: boards.boards.first { $0.id == boardID }?.name))
    }

    private func boardCreated(_ board: BoardSummary) {
        Analytics.capture(.boardCreated, properties: ["source": "save_sheet"])
        boards.insert(created: board)
    }

    /// While a save that created a board is out, the new board joins its intent and the product's boards count as
    /// unknown until the boards list has reloaded with it.
    private func newBoardJoinedSave(_ boardID: String, for productID: String, boardIDs: [String]) {
        guard var entry = entries[productID] else { return }
        if entry.queued == 1 { entry.intent?.boardIDs = boardIDs }
        entry.awaitingBoards = true
        entries[productID] = entry
        boardsVersions[productID, default: 0] += 1
    }

    private func boardsLoaded(for productID: String) {
        guard entries[productID]?.awaitingBoards == true else { return }
        entries[productID]?.awaitingBoards = false
        boardsVersions[productID, default: 0] += 1
    }

    private func offerShare(boardIDs: [String], countsBefore: [String: Int]) async {
        guard !sharePrompt.isSettled,
              let board = boards.boards.first(where: { boardIDs.contains($0.id) && (countsBefore[$0.id] ?? 0) == 0 })
        else { return }
        let hadTags = countsBefore.values.contains { $0 > 0 }
        let offered = await sharePrompt.offer(for: board, previousCount: 0) { hadTags }
        if offered { shareOffer = board }
    }

    private func show(_ toast: Toast) {
        if toast.undo != nil { toasts.removeAll { $0.undo != nil } }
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
