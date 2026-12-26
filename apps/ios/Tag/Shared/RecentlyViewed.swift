import Foundation
import Observation

/// The products whose Tag detail the account opened, newest first, kept only on this device.
/// They never say whether they are tagged: ``TagStore`` does.
@MainActor
@Observable
final class RecentlyViewed {
    /// The `UserDefaults` key prefix; the account id follows it.
    static let keyPrefix = "viewed.recent."
    /// The most products kept.
    static let limit = 12

    private(set) var products: [ProductCard]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String?

    /// - Parameters:
    ///   - accountID: The signed-in account, or `nil` to keep products only while the app is open.
    ///   - defaults: Where they are stored.
    init(accountID: String?, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = accountID.map(Self.key)
        products = key.flatMap { defaults.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode([ProductCard].self, from: $0) } ?? []
    }

    /// Forgets a deleted account's products on this device.
    ///
    /// - Parameters:
    ///   - accountID: The deleted account.
    ///   - defaults: Where they are stored.
    static func forget(accountID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(accountID))
    }

    /// Puts a product first, replacing what was kept of it before and leaving out whether it is tagged.
    ///
    /// - Parameter product: The product as it shows now.
    func add(_ product: ProductCard) {
        var product = product
        product.tagged = false
        products = Array(([product] + products.filter { $0.id != product.id }).prefix(Self.limit))
        if let key, let data = try? JSONEncoder().encode(products) { defaults.set(data, forKey: key) }
    }

    private static func key(_ accountID: String) -> String {
        keyPrefix + accountID.lowercased()
    }
}
