import Foundation
import Observation

/// The account's recent searches, newest first, kept only on this device.
@MainActor
@Observable
final class RecentSearches {
    /// The `UserDefaults` key prefix; the account id follows it.
    static let keyPrefix = "search.recent."
    /// The most searches kept.
    static let limit = 8

    private(set) var queries: [String]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String?

    /// - Parameters:
    ///   - accountID: The signed-in account, or `nil` to keep searches only while the screen is open.
    ///   - defaults: Where they are stored.
    init(accountID: String?, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = accountID.map(Self.key)
        queries = key.flatMap { defaults.stringArray(forKey: $0) } ?? []
    }

    /// Forgets a deleted account's searches on this device.
    ///
    /// - Parameters:
    ///   - accountID: The deleted account.
    ///   - defaults: Where they are stored.
    static func forget(accountID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(accountID))
    }

    /// Puts a search first, dropping an earlier one that differs only in case.
    func add(_ query: String) {
        save(Array(([query] + without(query)).prefix(Self.limit)))
    }

    /// Forgets one search.
    func remove(_ query: String) {
        save(without(query))
    }

    /// Forgets every search.
    func clear() {
        save([])
    }

    private static func key(_ accountID: String) -> String {
        keyPrefix + accountID.lowercased()
    }

    private func without(_ query: String) -> [String] {
        queries.filter { $0.caseInsensitiveCompare(query) != .orderedSame }
    }

    private func save(_ queries: [String]) {
        self.queries = queries
        if let key { defaults.set(queries, forKey: key) }
    }
}
