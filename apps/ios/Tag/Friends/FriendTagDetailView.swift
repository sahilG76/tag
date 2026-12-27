import SwiftUI

/// Tag detail opened from a friend's board or feed card. Its "From Maya's “Weekend market”" goes away once that board
/// can't be seen, checked when the screen or the app comes back.
struct FriendTagDetailView: View {
    let product: ProductCard
    let context: FriendContext
    /// Told when the board can no longer be seen.
    let becameUnavailable: () -> Void

    @State private var board: FriendBoardModel

    /// - Parameters:
    ///   - product: The product.
    ///   - context: The friend and board it was opened from.
    ///   - backend: The friends API.
    ///   - becameUnavailable: Told when the board can no longer be seen.
    init(product: ProductCard, context: FriendContext, backend: any FriendsBackend, becameUnavailable: @escaping () -> Void) {
        self.product = product
        self.context = context
        self.becameUnavailable = becameUnavailable
        _board = State(initialValue: FriendBoardModel(board: context.board, backend: backend))
    }

    var body: some View {
        TagDetailView(product: product, context: board.phase == .notAvailable ? nil : context)
            .task { await board.load() }
            .onReturnFromBackground { Task { await board.load() } }
            .onChange(of: board.phase) { _, phase in
                if phase == .notAvailable { becameUnavailable() }
            }
    }
}
