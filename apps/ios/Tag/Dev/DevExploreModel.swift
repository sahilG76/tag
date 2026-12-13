#if DEBUG
import APIClient
import Foundation
import Observation

/// Loads the developer-only Explore screen's products.
@MainActor
@Observable
final class DevExploreModel {
    /// Where the screen is in loading its products.
    enum Phase: Equatable {
        case loading
        case loaded([ProductCard])
        case failed(String)
    }

    private(set) var phase: Phase = .loading

    /// Fetches products, replacing whatever was shown. A cancelled load, such as one dropped when the
    /// environment changes, leaves the phase as it was instead of showing an error or stale products.
    ///
    /// - Parameter fetch: Returns the products to show.
    func load(_ fetch: () async throws -> [ProductCard]) async {
        if case .failed = phase { phase = .loading }
        do {
            let products = try await fetch()
            guard !Task.isCancelled else { return }
            phase = .loaded(products)
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            phase = .failed(String(describing: error))
        }
    }
}
#endif
