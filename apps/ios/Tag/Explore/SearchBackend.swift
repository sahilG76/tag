import APIClient
import Foundation

/// One page of search results.
struct SearchPage: Equatable, Sendable {
    let products: [ProductCard]
    /// Matching products across all pages.
    let total: Int
    /// Where the next page starts, or `nil` on the last page.
    let nextCursor: String?
}

/// Why a search call failed.
enum SearchError: Error, Equatable {
    case unexpectedResponse
}

/// The calls Explore's search makes.
@MainActor
protocol SearchBackend {
    /// Fetches a page of results.
    ///
    /// - Parameters:
    ///   - query: The search text, 1 to 100 characters.
    ///   - filters: What narrows and orders the results.
    ///   - cursor: Where the page starts, or `nil` for the first.
    func search(_ query: String, filters: SearchFilters, after cursor: String?) async throws -> SearchPage

    /// Counts the products a search would find.
    ///
    /// - Parameters:
    ///   - query: The search text.
    ///   - narrowing: The filters that change the count.
    func count(_ query: String, narrowing: SearchFilters.Narrowing) async throws -> Int

    /// Fetches searches to try: popular ones, then style names.
    func suggestions() async throws -> [String]
}

/// ``SearchBackend`` on the live API.
struct APISearchBackend: SearchBackend {
    let client: Client

    func search(_ query: String, filters: SearchFilters, after cursor: String?) async throws -> SearchPage {
        let price = PriceQuery(filters.narrowing.price)
        let response = try await client.searchProducts(query: .init(
            q: query,
            dept: Self.list(filters.narrowing.departments),
            color: Self.list(filters.narrowing.colors),
            price: price.preset.flatMap { .init(rawValue: $0.rawValue) },
            priceMin: price.min,
            priceMax: price.max,
            sort: .init(rawValue: filters.sort.rawValue),
            cursor: cursor
        ))
        guard case .ok(let ok) = response else { throw SearchError.unexpectedResponse }
        let page = try ok.body.json
        return SearchPage(products: page.products.map(ProductCard.init), total: page.total, nextCursor: page.nextCursor)
    }

    func count(_ query: String, narrowing: SearchFilters.Narrowing) async throws -> Int {
        let price = PriceQuery(narrowing.price)
        let response = try await client.countSearchResults(query: .init(
            q: query,
            dept: Self.list(narrowing.departments),
            color: Self.list(narrowing.colors),
            price: price.preset.flatMap { .init(rawValue: $0.rawValue) },
            priceMin: price.min,
            priceMax: price.max
        ))
        guard case .ok(let ok) = response else { throw SearchError.unexpectedResponse }
        return try ok.body.json.count
    }

    func suggestions() async throws -> [String] {
        guard case .ok(let ok) = try await client.getSearchSuggestions() else { throw SearchError.unexpectedResponse }
        let body = try ok.body.json
        return body.popular + body.styles.map(\.name)
    }

    private static func list<Value: RawRepresentable<String>>(_ picked: Set<Value>) -> String? {
        picked.isEmpty ? nil : picked.map(\.rawValue).sorted().joined(separator: ",")
    }
}

/// A ``PriceFilter`` as the API takes it: a preset, or a range in cents.
struct PriceQuery: Equatable {
    var preset: PricePreset?
    var min: Int?
    var max: Int?

    init(_ filter: PriceFilter?) {
        switch filter {
        case .preset(let preset): self.preset = preset
        case .range(let min, let max):
            self.min = min.map { $0 * 100 }
            self.max = max.map { $0 * 100 }
        case nil: break
        }
    }
}
