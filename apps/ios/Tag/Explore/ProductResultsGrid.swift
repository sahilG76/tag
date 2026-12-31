import DesignTokens
import SwiftUI

/// Which cards are on screen, to keep the viewer's place and count views when the grid's layout changes.
@MainActor
final class GridPlace {
    /// One card as it is drawn: a new layout or ranking makes a new one.
    struct Card: Hashable {
        let productID: String
        let layout: GridLayout
        let ranking: String?
    }

    private var visible = Set<Card>()
    private var held: String?
    private var settled: GridLayout?

    /// Notes that a card came on or went off screen.
    ///
    /// - Returns: Whether to count it as viewed now. Cards that pass by while a new layout settles don't count.
    func set(_ card: Card, visible isVisible: Bool) -> Bool {
        guard isVisible else {
            visible.remove(card)
            return false
        }
        visible.insert(card)
        return settled == card.layout
    }

    /// The product to stay at when the layout changes, or `nil` at the top of the grid.
    ///
    /// It stays the same until ``release()``, so going through several layouts comes back to the same place.
    ///
    /// - Parameter cards: The grid's cards in order, as drawn in the layout it is leaving.
    func hold(in cards: [Card]) -> String? {
        if held == nil { held = cards.first(where: visible.contains)?.productID }
        return held == cards.first?.productID ? nil : held
    }

    /// Lets go of the held product once the viewer scrolls, or goes to the top by tapping the clock.
    func release() {
        held = nil
    }

    /// Marks a layout as settled.
    ///
    /// - Parameter cards: The grid's cards in order, as drawn in that layout.
    /// - Returns: The cards on screen, to count as viewed.
    func settle(_ layout: GridLayout, cards: [Card]) -> [Card] {
        settled = layout
        visible = visible.filter { $0.layout == layout }
        return cards.filter(visible.contains)
    }
}

/// A scrolling masonry of product cards that loads more near its end, for the Explore feed and search results.
///
/// Changing the layout keeps the first card on screen in view.
struct ProductResultsGrid<Header: View>: View {
    let products: [ProductCard]
    /// Products to leave out until they are taken out of this set, their gaps closed.
    var hidden: Set<String> = []
    let layout: GridLayout
    /// Whether cards have the quick actions menu: a … beside the text, and press and hold.
    var hasQuickActions = false
    /// Where the cards are, sent with a Tag saved from one.
    let source: TagSource
    let hasMore: Bool
    let loadMoreFailed: Bool
    let loadMore: () async -> Void
    /// The ranking a product came from, or `nil` when its views aren't logged.
    var ranking: (ProductCard) -> String? = { _ in nil }
    /// Told each product whose card is at least half on screen and its ranking, again when the ranking changes.
    var viewed: (_ productID: String, _ ranking: String) -> Void = { _, _ in }
    /// What scrolls above the cards, from one screen edge to the other.
    @ViewBuilder let header: Header

    @State private var place = GridPlace()
    /// Whether the cards are laid out. Before that, the end of the grid is on screen without anyone scrolling to it.
    @State private var hasCards = false

    /// How many cards before the end the next page starts loading.
    private var loadAhead: Int { 8 }

    private var showing: [ProductCard] { products.filter { !hidden.contains($0.id) } }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 0) {
                    header
                    cards
                }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { place.release() }
            }
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 0 } action: { _, isAtTop in
                if isAtTop { place.release() }
            }
            .onChange(of: layout) { old, _ in
                guard let productID = place.hold(in: drawn(in: old)) else { return }
                scroll.scrollTo(productID, anchor: .top)
            }
            .task(id: layout) {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                place.settle(layout, cards: drawn(in: layout)).forEach(countView)
            }
        }
    }

    private var cards: some View {
        let showing = showing
        let triggers = Set(showing.suffix(loadAhead).map(\.id))
        return VStack(spacing: Theme.Spacing.space4) {
            MasonryGrid(items: products, layout: layout, aspectRatio: { $0.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio }, hidden: hidden) { product in
                let card = drawn(product, in: layout)
                NavigationLink(value: product) {
                    ProductCardView(product: product, layout: layout, source: source, hasQuickActions: hasQuickActions)
                }
                .buttonStyle(.plain)
                .quickActionsOnHold(hasQuickActions ? product : nil)
                .background {
                    Color.clear
                        .onScrollVisibilityChange(threshold: 0.5) { visible in
                            if place.set(card, visible: visible) { countView(card) }
                        }
                        .id(card)
                }
                .onAppear {
                    guard triggers.contains(product.id), !loadMoreFailed else { return }
                    Task { await loadMore() }
                }
            }
            .animation(.snappy, value: hidden)
            .onGeometryChange(for: Bool.self) { $0.size.height > 0 } action: { hasCards = $0 }
            if loadMoreFailed {
                VStack(spacing: Theme.Spacing.space2) {
                    Text("Couldn't load more")
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                    Button("Retry") { Task { await loadMore() } }
                        .buttonStyle(.bordered)
                        .tint(Theme.colors.lavender)
                }
            } else if hasMore, hasCards || showing.isEmpty {
                ProgressView()
                    .tint(Theme.colors.muted)
                    .frame(minHeight: 44)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible { Task { await loadMore() } }
                    }
                    .id(showing.count)
            }
        }
        .padding(.bottom, 96)
    }

    private func drawn(_ product: ProductCard, in layout: GridLayout) -> GridPlace.Card {
        GridPlace.Card(productID: product.id, layout: layout, ranking: ranking(product))
    }

    private func drawn(in layout: GridLayout) -> [GridPlace.Card] {
        showing.map { drawn($0, in: layout) }
    }

    private func countView(_ card: GridPlace.Card) {
        if let ranking = card.ranking { viewed(card.productID, ranking) }
    }
}

/// Photo-shaped placeholders on `surface-raised` while products load.
struct ProductGridPlaceholder: View {
    let layout: GridLayout

    var body: some View {
        ScrollView {
            MasonryGrid(items: PlaceholderCard.all, layout: layout, aspectRatio: \.aspectRatio) { placeholder in
                RoundedRectangle(cornerRadius: PhotoGrid.cardRadius)
                    .fill(Theme.colors.surfaceRaised)
                    .aspectRatio(placeholder.aspectRatio, contentMode: .fit)
                    .padding(.bottom, layout.estimatedDetailsHeight)
            }
        }
        .scrollDisabled(true)
        .accessibilityElement(children: .ignore)
    }
}
