import DesignTokens
import SwiftUI

/// The Explore tab's root: one ranked masonry feed, with search behind the button in its header.
struct ExploreView: View {
    @Environment(APIStore.self) private var api

    var body: some View {
        ExploreScreen(backend: APIExploreBackend(client: api.client), searchBackend: APISearchBackend(client: api.client))
            .id(api.environment.baseURL)
    }
}

/// Explore's screen over a given API: the feed, its loading, empty and error states, and the Tag detail it opens.
struct ExploreScreen: View {
    private enum Route: Hashable {
        case search
    }

    private let searchBackend: any SearchBackend

    @Environment(SessionModel.self) private var session
    @Environment(TagStore.self) private var tags
    @Environment(HiddenProducts.self) private var hidden
    @Environment(\.scenePhase) private var scenePhase
    @State private var feed: ExploreFeedModel
    @State private var viewed: ViewedCards

    @AppStorage(GridLayout.exploreKey) private var layout: GridLayout = .default

    /// - Parameters:
    ///   - backend: The Explore API.
    ///   - searchBackend: The search API.
    init(backend: any ExploreBackend, searchBackend: any SearchBackend) {
        self.searchBackend = searchBackend
        let viewed = ViewedCards(send: backend.recordViewed)
        _viewed = State(initialValue: viewed)
        _feed = State(initialValue: ExploreFeedModel(backend: backend) { await viewed.flush() })
    }

    var body: some View {
        NavigationStack {
            content
                .floatingControls { controls }
                .background(Theme.colors.ground.ignoresSafeArea())
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: ProductCard.self) { TagDetailView(product: $0) }
                .navigationDestination(for: Route.self) { _ in
                    SearchView(backend: searchBackend, accountID: session.userID?.uuidString.lowercased())
                }
        }
        .task { await feed.loadIfNeeded() }
        .postingToasts(feed.toast, to: tags)
        .onDisappear { Task { await viewed.flush() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { BackgroundTime.run("Log viewed cards") { await viewed.flush() } }
        }
    }

    private var controls: some View {
        HStack(spacing: Theme.Spacing.space2) {
            LayoutPicker(selection: $layout)
            NavigationLink(value: Route.search) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Theme.colors.text)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
                    .glassControl(in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
    }

    private var title: some View {
        TitleRow {
            Text("Explore")
                .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
        } controls: {
            controls
        }
        .padding(.leading, Theme.Spacing.space2)
        .padding(.bottom, Theme.Spacing.space3)
    }

    private var hasCards: Bool { feed.products.contains { !hidden.ids.contains($0.id) } }

    @ViewBuilder private var content: some View {
        if feed.phase == .loaded, hasCards || feed.hasMore {
            grid
        } else {
            VStack(spacing: 0) {
                title.padding(.horizontal, Theme.Spacing.space4)
                notice
            }
        }
    }

    @ViewBuilder private var notice: some View {
        switch feed.phase {
        case .loading:
            ProductGridPlaceholder(layout: layout)
                .accessibilityLabel("Loading Explore")
        case .failed:
            ProfileMessage(title: "Couldn't load Explore", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await feed.refresh() }
            }
        case .loaded:
            ProfileMessage(title: "Nothing to explore yet", message: "New products are on their way.", actionTitle: "Refresh") {
                Task { await feed.refresh() }
            }
        }
    }

    private var grid: some View {
        ProductResultsGrid(
            products: feed.products,
            hidden: hidden.ids,
            layout: layout,
            hasQuickActions: true,
            source: .explore,
            hasMore: feed.hasMore,
            loadMoreFailed: feed.loadMoreFailed,
            loadMore: { await feed.loadMore() },
            ranking: { feed.requestID(for: $0.id) },
            viewed: { viewed.record($0, requestID: $1) }
        ) {
            title.padding(.horizontal, PhotoGrid.headerInset)
        }
        .tagRefreshable { await Task { await feed.refresh() }.value }
    }
}

#Preview {
    let api = APIStore()
    let tags = TagStore.live(api: api, accountID: nil)
    ExploreView()
        .environment(api)
        .environment(SessionModel(backend: APISessionBackend(api: api)))
        .environment(tags)
        .environment(HiddenProducts(backend: APIHiddenProductsBackend(api: api), tags: tags))
        .environment(RecentlyViewed(accountID: nil))
        .preferredColorScheme(.dark)
}
