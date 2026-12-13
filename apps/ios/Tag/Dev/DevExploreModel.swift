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
    private(set) var environment: APIEnvironment?

    /// Fetches products from an environment, replacing whatever was shown.
    ///
    /// Switching to a new environment shows `.loading` at once, so the old environment's products never stay
    /// on screen. A result is dropped when its load was cancelled, or when the environment changed while it was
    /// in flight, so a refresh started before a switch never overwrites the new environment's products.
    ///
    /// - Parameters:
    ///   - environment: The environment `fetch` reads from.
    ///   - fetch: Returns the products to show.
    func load(from environment: APIEnvironment, _ fetch: () async throws -> [ProductCard]) async {
        if environment != self.environment {
            self.environment = environment
            phase = .loading
        } else if case .failed = phase {
            phase = .loading
        }
        do {
            let products = try await fetch()
            guard isCurrent(environment) else { return }
            phase = .loaded(products)
        } catch {
            guard isCurrent(environment), !TagAPI.isCancellation(error) else { return }
            phase = .failed(String(describing: error))
        }
    }

    private func isCurrent(_ environment: APIEnvironment) -> Bool {
        !Task.isCancelled && environment == self.environment
    }
}
#endif
