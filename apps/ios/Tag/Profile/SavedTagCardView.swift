import DesignTokens
import SwiftUI

/// A card for one of the viewer's own Tags on Profile: the full photo with its price and the Tag button, then the
/// title and a caption below in Default and Wide. Compact shows the photo only.
///
/// The Tag button is live: it reopens the save sheet to change the Tag's boards or remove it. Profile has no Tag
/// source of its own yet, so it sends ``TagSource/detail``.
struct SavedTagCardView: View {
    /// The source Profile cards send with a Tag saved from their button.
    static let source = TagSource.detail

    let product: ProductCard
    let layout: GridLayout
    /// The line under the title: price · store on a board, where it lives on Tags.
    let caption: String
    /// In a board's edit mode the price and Tag button give way to the drag handle and ✕.
    var showsPhotoChips = true

    @Environment(TagStore.self) private var tags

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            ProductPhoto(image: product.image, cdnWidth: layout.cdnWidth)
                .overlay(alignment: .topLeading) {
                    if showsPhotoChips { priceChip }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsPhotoChips {
                        TagButton(product: product, size: layout.tagButtonSize, source: Self.source)
                            .padding(layout.tagButtonSize.inset)
                    }
                }
                .clipShape(.rect(cornerRadius: PhotoGrid.cardRadius))
            if layout.showsDetails {
                VStack(alignment: .leading, spacing: 0) {
                    Text(product.title)
                        .font(Theme.Typography.label.font)
                        .foregroundStyle(Theme.colors.text)
                    Text(caption)
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                    if !product.available {
                        Text("No longer available")
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.redText)
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, PhotoGrid.textInset)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(product.available ? "\(product.title), \(caption)" : "\(product.title), \(caption), no longer available")
        .accessibilityAction(named: tags.isTagged(product) ? "Change Tag" : "Tag this") {
            tags.tapTagButton(product, source: Self.source)
        }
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
}

extension ProductCard {
    /// `$68.00 · Field Supply`, or the store alone without a price.
    var priceAndStore: String {
        [price, store].compactMap(\.self).joined(separator: " · ")
    }
}
