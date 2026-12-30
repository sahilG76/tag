import DesignTokens
import SwiftUI

/// A card for one of the viewer's own Tags on Profile: the full photo with its price and the Tag button, then the
/// title and a caption below in Default and Wide. Compact shows the photo and Tag button only, and marks what is no longer available.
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
    /// In a board's edit mode the price and Tag button give way to the drag handle and ✕, and Compact's mark moves below them.
    var showsPhotoChips = true

    @Environment(TagStore.self) private var tags

    private var pill: PhotoPill.Content? {
        let content = PhotoPill.Content.on(product, in: layout)
        return showsPhotoChips || content == .unavailable ? content : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            ProductPhoto(image: product.image, cdnWidth: layout.cdnWidth)
                .overlay(alignment: showsPhotoChips ? .topLeading : .bottomLeading) {
                    if let pill { PhotoPill(content: pill) }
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
}

extension ProductCard {
    /// `$68.00 · Field Supply`, or the store alone without a price.
    var priceAndStore: String {
        [price, store].compactMap(\.self).joined(separator: " · ")
    }
}
