import DesignTokens
import SwiftUI

/// The product card on every grid: the full photo with its price and Tag button, then title and price · store
/// below in Default and Wide. Compact shows the photo and Tag button only, and marks what is no longer available.
struct ProductCardView: View {
    let product: ProductCard
    let layout: GridLayout
    /// Where the card is, sent with a Tag saved from its button.
    let source: TagSource
    /// Whether a … beside the text opens the product's quick actions while it isn't tagged. Compact has no text, so no ….
    var hasQuickActions = false

    @Environment(TagStore.self) private var tags
    @Environment(HiddenProducts.self) private var hidden: HiddenProducts?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            ProductPhoto(image: product.image, cdnWidth: layout.cdnWidth)
                .overlay(alignment: .topLeading) {
                    if let content = PhotoPill.Content.on(product, in: layout) { PhotoPill(content: content) }
                }
                .overlay(alignment: .bottomTrailing) {
                    TagButton(product: product, size: layout.tagButtonSize, source: source)
                        .padding(layout.tagButtonSize.inset)
                }
                .clipShape(.rect(cornerRadius: PhotoGrid.cardRadius))
            if layout.showsDetails {
                HStack(spacing: 0) {
                    details
                    if hasQuickActions, !tags.isTagged(product) {
                        QuickActionsButton(product: product, color: Theme.colors.muted)
                            .padding(.vertical, -6)
                            .padding(.leading, -4)
                            .padding(.trailing, -6)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: tags.isTagged(product) ? "Change Tag" : "Tag this") {
            tags.tapTagButton(product, source: source)
        }
        .accessibilityActions {
            if hasQuickActions, let hidden, !tags.isTagged(product) {
                Button(QuickActions.suggestLessTitle) { hidden.hide(product.id) }
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(product.title)
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.text)
            Text([product.price, product.store].compactMap(\.self).joined(separator: " · "))
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
            if !product.available {
                Text("No longer available")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, PhotoGrid.textInset)
    }
}

#Preview {
    let product = ProductCard(
        id: "a", title: "Linen camp shirt, natural", store: "Field Supply", price: "$68.00",
        image: ProductImage(key: "p/a", width: 1080, height: 1350, blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj"),
        available: true
    )
    HStack(alignment: .top, spacing: PhotoGrid.gap) {
        ProductCardView(product: product, layout: .default, source: .explore)
        ProductCardView(product: product, layout: .compact, source: .explore)
    }
    .padding()
    .background(Theme.colors.ground)
    .environment(TagStore.live(api: APIStore(), accountID: nil))
}
