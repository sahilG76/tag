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
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    content
                }
            }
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

    private var header: some View {
        HStack(spacing: Theme.Spacing.space3) {
            Text("Explore")
                .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            LayoutPicker(selection: $layout)
            NavigationLink(value: Route.search) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Theme.colors.text)
                    .frame(width: 44, height: 44)
                    .background(Theme.colors.surface, in: .circle)
                    .overlay { Circle().strokeBorder(Theme.colors.lineStrong) }
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
        .frame(minHeight: 44)
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space4)
    }

    @ViewBuilder private var content: some View {
        switch feed.phase {
        case .loading:
            ProductGridPlaceholder(layout: layout)
                .accessibilityLabel("Loading Explore")
        case .failed:
            ProfileMessage(title: "Couldn't load Explore", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await feed.refresh() }
            }
        case .loaded where feed.products.isEmpty:
            ProfileMessage(title: "Nothing to explore yet", message: "New products are on their way.", actionTitle: "Refresh") {
                Task { await feed.refresh() }
            }
        case .loaded:
            grid
        }
    }

    private var grid: some View {
        ProductResultsGrid(
            products: feed.products,
            layout: layout,
            source: .explore,
            hasMore: feed.hasMore,
            loadMoreFailed: feed.loadMoreFailed,
            loadMore: { await feed.loadMore() },
            ranking: { feed.requestID(for: $0.id) },
            viewed: { viewed.record($0, requestID: $1) }
        )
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
        .environment(RecentlyViewed(accountID: nil))
        .preferredColorScheme(.dark)
}
