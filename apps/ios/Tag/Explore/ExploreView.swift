import DesignTokens
import SwiftUI

/// The Explore tab's root: one ranked masonry feed.
struct ExploreView: View {
    @Environment(APIStore.self) private var api

    var body: some View {
        ExploreScreen(backend: APIExploreBackend(client: api.client))
            .id(api.environment.baseURL)
    }
}

/// Explore's screen over a given API: the feed, its loading, empty and error states, and the Tag detail it opens.
struct ExploreScreen: View {
    @Environment(TagStore.self) private var tags
    @Environment(\.scenePhase) private var scenePhase
    @State private var feed: ExploreFeedModel
    @State private var viewed: ViewedCards

    private static let layout = GridLayout.default

    /// - Parameter backend: The Explore API.
    init(backend: any ExploreBackend) {
        _feed = State(initialValue: ExploreFeedModel(backend: backend))
        _viewed = State(initialValue: ViewedCards(send: backend.recordViewed))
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
        }
        .task { await feed.loadIfNeeded() }
        .postingToasts(feed.toast, to: tags)
        .onDisappear { Task { await viewed.flush() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { Task { await viewed.flush() } }
        }
    }

    private var header: some View {
        HStack {
            Text("Explore")
                .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
        .frame(minHeight: 44)
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space4)
    }

    @ViewBuilder private var content: some View {
        switch feed.phase {
        case .loading:
            ProductGridPlaceholder(layout: Self.layout)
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
        ScrollView {
            ProductResultsGrid(
                products: feed.products,
                layout: Self.layout,
                source: .explore,
                hasMore: feed.hasMore,
                loadMoreFailed: feed.loadMoreFailed,
                loadMore: { await feed.loadMore() },
                viewed: { product in
                    guard let requestID = feed.requestID(for: product.id) else { return }
                    viewed.record(product.id, requestID: requestID)
                }
            )
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        .refreshable { await Task { await feed.refresh() }.value }
    }
}

#Preview {
    let api = APIStore()
    let tags = TagStore.live(api: api, accountID: nil)
    ExploreView()
        .environment(api)
        .environment(tags)
        .preferredColorScheme(.dark)
}
