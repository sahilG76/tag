import Foundation
import Observation

/// The Filters sheet's live count for one search. It only ever answers for the filters it is asked about.
@MainActor
@Observable
final class FilterCount {
    private var counts: [SearchFilters.Narrowing: Int]

    @ObservationIgnored private let query: String
    @ObservationIgnored private let backend: any SearchBackend
    @ObservationIgnored private let debounce: Duration

    /// - Parameters:
    ///   - query: The search being filtered.
    ///   - known: The current results' filters and total, when they have loaded.
    ///   - backend: The search API.
    ///   - debounce: How long filters must hold still before they are counted.
    init(
        query: String,
        known: (narrowing: SearchFilters.Narrowing, total: Int)?,
        backend: any SearchBackend,
        debounce: Duration = .milliseconds(250)
    ) {
        self.query = query
        self.backend = backend
        self.debounce = debounce
        counts = known.map { [$0.narrowing: $0.total] } ?? [:]
    }

    /// How many products match these filters, or `nil` until they have been counted.
    func count(for filters: SearchFilters) -> Int? {
        counts[filters.narrowing]
    }

    /// The Show button's title, with the count once it is known.
    func buttonTitle(for filters: SearchFilters) -> String {
        guard let count = count(for: filters) else { return "Show results" }
        return count == 1 ? "Show 1 result" : "Show \(count.formatted()) results"
    }

    /// Counts these filters unless they already are. Cancelling it, as when the filters change again, skips the call.
    func update(for filters: SearchFilters) async {
        let narrowing = filters.narrowing
        guard counts[narrowing] == nil else { return }
        try? await Task.sleep(for: debounce)
        guard !Task.isCancelled, let count = try? await backend.count(query, narrowing: narrowing) else { return }
        counts[narrowing] = count
    }
}
