import DesignTokens
import SwiftUI

/// A masonry of product cards that loads more near its end, for the Explore feed and search results.
struct ProductResultsGrid: View {
    let products: [ProductCard]
    let layout: GridLayout
    /// Where the cards are, sent with a Tag saved from one.
    let source: TagSource
    let hasMore: Bool
    let loadMoreFailed: Bool
    let loadMore: () async -> Void
    /// The ranking a product came from, or `nil` when its views aren't logged.
    var ranking: (ProductCard) -> String? = { _ in nil }
    /// Told each product whose card is at least half on screen and its ranking, again when the ranking changes.
    var viewed: (_ product: ProductCard, _ ranking: String) -> Void = { _, _ in }

    /// How many cards before the end the next page starts loading.
    private static let loadAhead = 8

    var body: some View {
        let triggers = Set(products.suffix(Self.loadAhead).map(\.id))
        VStack(spacing: Theme.Spacing.space4) {
            MasonryGrid(items: products, layout: layout, aspectRatio: { $0.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio }) { product in
                NavigationLink(value: product) {
                    ProductCardView(product: product, layout: layout, source: source)
                }
                .buttonStyle(.plain)
                .background {
                    if let ranking = ranking(product) {
                        Color.clear
                            .onScrollVisibilityChange(threshold: 0.5) { visible in
                                if visible { viewed(product, ranking) }
                            }
                            .id(ranking)
                    }
                }
                .onAppear {
                    guard triggers.contains(product.id), !loadMoreFailed else { return }
                    Task { await loadMore() }
                }
            }
            if loadMoreFailed {
                VStack(spacing: Theme.Spacing.space2) {
                    Text("Couldn't load more")
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                    Button("Retry") { Task { await loadMore() } }
                        .buttonStyle(.bordered)
                        .tint(Theme.colors.lavender)
                }
            } else if hasMore {
                ProgressView()
                    .tint(Theme.colors.muted)
                    .frame(minHeight: 44)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible { Task { await loadMore() } }
                    }
                    .id(products.count)
            }
        }
        .padding(.bottom, 96)
    }
}

/// Photo-shaped placeholders on `surface-raised` while products load.
struct ProductGridPlaceholder: View {
    let layout: GridLayout

    var body: some View {
        ScrollView {
            MasonryGrid(items: PlaceholderCard.all, layout: layout, aspectRatio: \.aspectRatio) { placeholder in
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .fill(Theme.colors.surfaceRaised)
                    .aspectRatio(placeholder.aspectRatio, contentMode: .fit)
                    .padding(.bottom, layout.estimatedDetailsHeight)
            }
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        .scrollDisabled(true)
        .accessibilityElement(children: .ignore)
    }
}
