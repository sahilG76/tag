import APIClient
import Foundation

/// What Tag detail shows for one product.
struct ProductDetail: Equatable, Sendable {
    let card: ProductCard
    /// Department names to show, e.g. `Men's`, `Women's`, `Unisex`.
    let departments: [String]
    let fitNote: String?
    /// The product's top visible style label, only once the viewer has tagged it.
    let styleLabel: String?
    /// Every distinct photo: the main one, then the extras in the store's order, each key once.
    let photos: [ProductImage]
    /// The path of the View at [store] link, relative to the API origin.
    let outPath: String
    /// Whether the store may be linked. When false, View at [store] is left out.
    let hasStoreLink: Bool

    /// The View at [store] link, which logs the click and redirects to the store.
    ///
    /// - Parameter apiBase: The current API origin.
    /// - Returns: `outPath` resolved against `apiBase`.
    func outURL(apiBase: URL) -> URL? {
        URL(string: outPath, relativeTo: apiBase)?.absoluteURL
    }

    /// Drops repeated photos, keeping the first of each key, since the store can list the same photo twice.
    ///
    /// - Parameter photos: Photos in display order.
    /// - Returns: The photos with each key once, in order.
    static func distinctPhotos(_ photos: [ProductImage]) -> [ProductImage] {
        var seen = Set<String>()
        return photos.filter { seen.insert($0.key).inserted }
    }

    /// The name shown for a department from the catalog.
    ///
    /// - Parameter department: A catalog department: `men`, `women` or `unisex`.
    /// - Returns: `Men's`, `Women's` or `Unisex`; any other value capitalized.
    static func departmentName(_ department: String) -> String {
        switch department.lowercased() {
        case "men": "Men's"
        case "women": "Women's"
        case "unisex": "Unisex"
        default: department.capitalized
        }
    }
}

extension ProductDetail {
    /// Builds Tag detail's data from the API's product.
    ///
    /// - Parameter detail: The response of `GET /v1/products/{id}`.
    init(_ detail: Components.Schemas.ProductDetail) {
        let card = ProductCard(detail.value1)
        let extras = detail.value2.extraImages.map {
            ProductImage(key: $0.key, width: $0.width, height: $0.height, blurhash: nil)
        }
        self.init(
            card: card,
            departments: detail.value2.department.map(Self.departmentName),
            fitNote: detail.value2.fitNote,
            styleLabel: detail.value2.styleLabel?.name,
            photos: Self.distinctPhotos((card.image.map { [$0] } ?? []) + extras),
            outPath: detail.value2.outPath,
            hasStoreLink: detail.value2.hasStoreLink
        )
    }
}
