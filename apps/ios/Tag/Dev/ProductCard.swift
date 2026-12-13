#if DEBUG
import APIClient
import Foundation

/// What the developer-only Explore screen shows for one product.
struct ProductCard: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let store: String
    let price: String?
    let image: ProductImage?
    let available: Bool
}

/// A product's main photo: its CDN key, size and blurhash placeholder.
struct ProductImage: Equatable, Sendable {
    let key: String
    let width: Int
    let height: Int
    let blurhash: String?

    /// Width over height, for sizing a card before the photo loads.
    var aspectRatio: CGFloat { CGFloat(width) / CGFloat(height) }

    /// The photo's URL on the image CDN, or `nil` when the build has no CDN configured.
    ///
    /// - Parameter base: The CDN origin, from the `TagImageBaseURL` Info.plist key by default.
    /// - Returns: `base` with the key appended.
    func url(base: URL? = ProductImage.cdnBaseURL) -> URL? {
        base?.appending(path: key)
    }

    /// The image CDN origin from the `TagImageBaseURL` Info.plist key, set by the `TAG_IMAGE_BASE_URL` build setting.
    static let cdnBaseURL: URL? = (Bundle.main.object(forInfoDictionaryKey: "TagImageBaseURL") as? String)
        .flatMap { $0.isEmpty ? nil : URL(string: $0) }
}

extension ProductCard {
    /// Builds a card from the API's developer-only product.
    ///
    /// - Parameter product: One product from `GET /v1/dev/products`.
    init(_ product: Components.Schemas.DevProductCard) {
        self.init(
            id: product.id,
            title: product.title,
            store: product.store,
            price: product.priceCents.map { Self.formatPrice(cents: $0, currency: product.currency) },
            image: product.image.map {
                ProductImage(key: $0.key, width: $0.width, height: $0.height, blurhash: $0.blurhash)
            },
            available: product.available
        )
    }

    /// Formats a price in minor units, e.g. `18800` `USD` as `$188.00`.
    ///
    /// - Parameters:
    ///   - cents: The price in the currency's minor unit.
    ///   - currency: An ISO 4217 code.
    ///   - locale: The locale to format for.
    /// - Returns: The formatted price.
    static func formatPrice(cents: Int, currency: String, locale: Locale = .current) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: currency).locale(locale))
    }
}
#endif
