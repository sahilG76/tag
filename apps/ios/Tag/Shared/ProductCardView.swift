import DesignTokens
import SwiftUI

/// The product card on every grid: the full photo with its price and Tag button, then title and price · store
/// below in Default and Wide. Compact shows the photo only.
struct ProductCardView: View {
    let product: ProductCard
    let layout: GridLayout

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            ProductPhoto(image: product.image, cdnWidth: layout.cdnWidth)
                .overlay(alignment: .topLeading) { priceChip }
                .overlay(alignment: .bottomTrailing) {
                    TagButton(tagged: false, size: layout.tagButtonSize)
                        .padding(layout.tagButtonSize.inset)
                }
                .clipShape(.rect(cornerRadius: Theme.Radius.md))
            if layout.showsDetails {
                details
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var priceChip: some View {
        if let price = product.price {
            Text(price)
                .font(layout == .compact ? Theme.Typography.caption.font.weight(.bold) : Theme.Typography.overline.font)
                .foregroundStyle(Theme.colors.text)
                .padding(.horizontal, layout == .compact ? 6 : 9)
                .frame(height: layout == .compact ? 20 : 24)
                .background(Theme.colors.photoChip, in: .capsule)
                .padding(layout == .compact ? 6 : 10)
                .accessibilityHidden(true)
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
        .padding(.horizontal, 2)
    }
}

#Preview {
    let product = ProductCard(
        id: "a", title: "Linen camp shirt, natural", store: "Field Supply", price: "$68.00",
        image: ProductImage(key: "p/a", width: 1080, height: 1350, blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj"),
        available: true
    )
    HStack(alignment: .top, spacing: 12) {
        ProductCardView(product: product, layout: .default)
        ProductCardView(product: product, layout: .compact)
    }
    .padding()
    .background(Theme.colors.ground)
}
