import APIClient
import Foundation

/// What a product card shows for one product.
struct ProductCard: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let title: String
    let store: String
    let price: String?
    let image: ProductImage?
    let available: Bool
    /// Whether the viewer had tagged it when it was loaded. ``TagStore`` holds any change since.
    var tagged = false

    /// Everything but ``tagged``, which would be out of date once read back.
    private enum CodingKeys: CodingKey {
        case id, title, store, price, image, available
    }
}

/// A product photo on the image CDN: its key, size and blurhash placeholder.
struct ProductImage: Hashable, Codable, Sendable {
    let key: String
    let width: Int
    let height: Int
    let blurhash: String?

    /// Width over height, for sizing a card before the photo loads.
    var aspectRatio: CGFloat { CGFloat(width) / CGFloat(height) }

    /// The URL of one of the photo's fixed widths on the image CDN, or `nil` when the build has no CDN configured.
    ///
    /// - Parameters:
    ///   - cdnWidth: One of the widths the pipeline makes, e.g. ``CDNWidth/default``.
    ///   - base: The CDN origin, from the `TagImageBaseURL` Info.plist key by default.
    /// - Returns: `<base>/<key>/<width>.webp`.
    func url(_ cdnWidth: CDNWidth, base: URL? = ProductImage.cdnBaseURL) -> URL? {
        base?.appending(path: key).appending(path: "\(cdnWidth.rawValue).webp")
    }

    /// The image CDN origin from the `TagImageBaseURL` Info.plist key, set by the `TAG_IMAGE_BASE_URL` build setting.
    static let cdnBaseURL: URL? = (Bundle.main.object(forInfoDictionaryKey: "TagImageBaseURL") as? String)
        .flatMap { $0.isEmpty ? nil : URL(string: $0) }
}

/// The fixed widths, in pixels, the pipeline makes of each photo.
///
/// The main photo comes in all four; extra photos only in ``default`` and ``detail``.
enum CDNWidth: Int, Sendable {
    case compact = 360
    case `default` = 540
    case wide = 1080
    case detail = 1440
}

extension ProductCard {
    /// Builds a card from the API's product card.
    ///
    /// - Parameter product: A product card from the API.
    init(_ product: Components.Schemas.ProductCard) {
        self.init(
            id: product.id,
            title: product.title,
            store: product.store,
            price: product.priceCents.map { Self.formatPrice(cents: $0, currency: product.currency) },
            image: product.image.map {
                ProductImage(key: $0.key, width: $0.width, height: $0.height, blurhash: $0.blurhash)
            },
            available: product.available,
            tagged: product.tagged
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
