#if DEBUG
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

    /// Fetches products, replacing whatever was shown.
    ///
    /// - Parameter fetch: Returns the products to show.
    func load(_ fetch: () async throws -> [ProductCard]) async {
        if case .failed = phase { phase = .loading }
        do {
            phase = .loaded(try await fetch())
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(String(describing: error))
        }
    }
}
#endif
