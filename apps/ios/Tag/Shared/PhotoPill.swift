import DesignTokens
import SwiftUI

/// The pill in a product photo's corner: the price in Default and Wide. Compact shows photos only, so there it marks
/// just what can no longer be bought.
///
/// It grows with the text size, then shrinks its text to stay inside the photo.
struct PhotoPill: View {
    /// What the pill says.
    enum Content: Equatable {
        case price(String)
        case unavailable

        /// What to show on a product's photo.
        ///
        /// - Parameters:
        ///   - product: The product in the photo.
        ///   - layout: The grid's layout.
        /// - Returns: The pill's content, or `nil` for a photo without one.
        static func on(_ product: ProductCard, in layout: GridLayout) -> Content? {
            guard layout.showsDetails else { return product.available ? nil : .unavailable }
            return product.price.map(Content.price)
        }
    }

    let content: Content

    var body: some View {
        switch content {
        case .price(let price):
            pill(price, fill: Theme.colors.photoChip, foreground: Theme.colors.text, minHeight: 24, inset: 10)
                .accessibilityHidden(true)
        case .unavailable:
            pill("Unavailable", fill: Theme.colors.red, foreground: Theme.colors.onRed, minHeight: 20, inset: 6)
                .accessibilityLabel("No longer available")
        }
    }

    private func pill(_ text: String, fill: Color, foreground: Color, minHeight: CGFloat, inset: CGFloat) -> some View {
        Text(text)
            .font(Theme.Typography.overline.font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.3)
            .padding(.horizontal, minHeight * 3 / 8)
            .padding(.vertical, 2)
            .frame(minHeight: minHeight)
            .background(fill, in: .capsule)
            .padding(inset)
    }
}
