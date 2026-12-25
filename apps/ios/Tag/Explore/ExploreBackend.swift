import APIClient
import Foundation

/// One page of the ranked Explore feed.
struct ExplorePage: Equatable, Sendable {
    /// The ranking the page came from, sent with viewed cards.
    let requestID: String
    let products: [ProductCard]
    /// Where the next page starts, or `nil` on the last page.
    let nextCursor: String?
}

/// Why an Explore call failed.
enum ExploreError: Error, Equatable {
    case unexpectedResponse
    /// The cursor's ranking has expired: start again without a cursor.
    case feedExpired
}

/// The calls the Explore feed makes.
@MainActor
protocol ExploreBackend {
    /// Fetches a page of the feed.
    ///
    /// - Parameter cursor: Where to continue a ranking, or `nil` to rank again from the top.
    /// - Throws: ``ExploreError/feedExpired`` when the cursor's ranking is gone.
    func page(after cursor: String?) async throws -> ExplorePage

    /// Logs cards the viewer saw.
    ///
    /// - Parameters:
    ///   - productIDs: Up to 100 products from one ranking.
    ///   - requestID: The ranking they came from.
    func recordViewed(_ productIDs: [String], requestID: String) async throws
}

/// ``ExploreBackend`` on the live API.
struct APIExploreBackend: ExploreBackend {
    let client: Client

    func page(after cursor: String?) async throws -> ExplorePage {
        switch try await client.getExplore(query: .init(cursor: cursor)) {
        case .ok(let ok):
            let page = try ok.body.json
            return ExplorePage(
                requestID: page.requestId,
                products: page.products.map(ProductCard.init),
                nextCursor: page.nextCursor
            )
        case .gone:
            throw ExploreError.feedExpired
        default:
            throw ExploreError.unexpectedResponse
        }
    }

    func recordViewed(_ productIDs: [String], requestID: String) async throws {
        let body = Components.Schemas.Impressions(productIds: productIDs, requestId: requestID)
        guard case .noContent = try await client.postImpressions(body: .json(body)) else {
            throw ExploreError.unexpectedResponse
        }
    }
}
