import APIClient
import Foundation
import Observation

/// Loads Tag detail's product.
@MainActor
@Observable
final class TagDetailModel {
    /// Where Tag detail is in loading its product.
    enum Phase: Equatable {
        case loading
        case loaded(ProductDetail)
        case failed(String)
    }

    private(set) var phase: Phase = .loading

    /// Fetches the product, keeping a loaded product on screen while it refreshes and when a refresh fails.
    ///
    /// A cancelled load leaves the phase as it was.
    ///
    /// - Parameter fetch: Returns the product.
    func load(_ fetch: () async throws -> ProductDetail) async {
        if case .failed = phase { phase = .loading }
        do {
            let detail = try await fetch()
            guard !Task.isCancelled else { return }
            phase = .loaded(detail)
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            if case .loaded = phase { return }
            phase = .failed(String(describing: error))
        }
    }
}
