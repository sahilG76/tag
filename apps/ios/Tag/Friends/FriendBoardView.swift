import DesignTokens
import SwiftUI

/// Friend board: one of a friend's boards, read-only, in Compact, Default or Wide. Products can be tagged from it.
///
/// It is read again whenever the screen or the app comes back, so a board made private meanwhile leaves the screen.
struct FriendBoardView: View {
    @State private var model: FriendBoardModel
    @AppStorage("layout.friendBoard") private var layout: GridLayout = .default
    @Environment(\.dynamicTypeSize) private var textSize
    /// Whether the layout switch has scrolled off the page and floats in the navigation bar.
    @State private var switchFloats = false

    private let boardID: String
    private let owner: Friend
    private let backend: any FriendsBackend
    private let becameUnavailable: () -> Void

    /// - Parameters:
    ///   - board: The board as the last screen named it.
    ///   - owner: The friend whose board it is.
    ///   - backend: The friends API.
    ///   - becameUnavailable: Told when the board can no longer be seen.
    init(board: FriendBoardName, owner: Friend, backend: any FriendsBackend, becameUnavailable: @escaping () -> Void) {
        _model = State(initialValue: FriendBoardModel(board: board, backend: backend))
        boardID = board.id
        self.owner = owner
        self.backend = backend
        self.becameUnavailable = becameUnavailable
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            content
        }
        .edgeToEdgePage()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if switchFloats {
                ToolbarItem(placement: .topBarTrailing) { LayoutPicker(selection: $layout) }
                    .sharedBackgroundVisibility(.hidden)
            }
        }
        .navigationDestination(for: ProductCard.self) { product in
            FriendTagDetailView(
                product: product,
                context: FriendContext(friend: owner, board: FriendBoardName(id: boardID, name: model.name)),
                backend: backend, becameUnavailable: becameUnavailable
            )
        }
        .task { await model.load() }
        .onReturnFromBackground { Task { await model.load() } }
        .onChange(of: model.phase) { _, phase in
            if phase == .notAvailable { becameUnavailable() }
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.name)
                .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
                .foregroundStyle(Theme.colors.text)
            Text("\(owner.firstName)'s board")
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
        }
        .lineLimit(textSize.isAccessibilitySize ? nil : 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, Theme.Spacing.space1)
        .padding(.bottom, Theme.Spacing.space3)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            VStack(spacing: 0) {
                title.padding(.horizontal, Theme.Spacing.space4)
                ProductGridPlaceholder(layout: layout)
                    .padding(.top, 46)
                    .accessibilityLabel("Loading")
            }
        case .failed:
            VStack(spacing: 0) {
                title.padding(.horizontal, Theme.Spacing.space4)
                ProfileMessage(title: "Couldn't load this board", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await model.load() }
                }
            }
        case .notAvailable:
            NotAvailableMessage(title: "This board is no longer shared")
        case .loaded where model.products.isEmpty:
            ScrollView {
                title.padding(.horizontal, Theme.Spacing.space4)
                ProfileMessage(
                    title: "Nothing here yet",
                    message: "\(owner.firstName) hasn't added Tags to this board.",
                    actionTitle: nil, action: nil
                )
                .containerRelativeFrame(.vertical) { height, _ in height * 0.7 }
            }
            .tagRefreshable { await reload() }
        case .loaded:
            ProductResultsGrid(
                products: model.products, layout: layout, source: .friendBoard,
                hasMore: false, loadMoreFailed: false, loadMore: {}
            ) {
                title.padding(.horizontal, PhotoGrid.headerInset)
                HStack {
                    Text(model.countLabel)
                        .font(.custom(Theme.Typography.family, size: 13))
                        .foregroundStyle(Theme.colors.muted)
                    Spacer()
                    LayoutPicker(selection: $layout)
                        .handsOver(to: $switchFloats)
                }
                .padding(.horizontal, PhotoGrid.headerInset)
                .padding(.bottom, Theme.Spacing.space3)
            }
            .tagRefreshable { await reload() }
        }
    }

    private func reload() async {
        await Task { await model.load() }.value
    }
}
