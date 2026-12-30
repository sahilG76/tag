import Foundation
import Observation

/// The signed-in person's own profile, shared by every screen that shows it, so a saved edit shows everywhere at once.
///
/// The last known profile is kept on this device, so it still shows when it can't be loaded.
@MainActor
@Observable
final class AccountStore {
    /// The `UserDefaults` key prefix; the account id follows it.
    static let keyPrefix = "account.profile."

    /// The last known profile; `nil` until it has loaded once on this device.
    private(set) var profile: AccountProfile?
    /// Whether ``profile`` came from the API since the app opened, not only from this device.
    private(set) var isCurrent = false

    @ObservationIgnored let backend: any AccountBackend
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String?
    @ObservationIgnored private var revision = 0

    /// - Parameters:
    ///   - backend: The profile calls.
    ///   - accountID: The signed-in account, or `nil` to keep the profile only while the app is open.
    ///   - defaults: Where the profile is stored.
    init(backend: any AccountBackend, accountID: String? = nil, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.defaults = defaults
        key = accountID.map(Self.key)
        profile = key.flatMap { defaults.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(AccountProfile.self, from: $0) }
    }

    /// Forgets a deleted account's profile on this device.
    ///
    /// - Parameters:
    ///   - accountID: The deleted account.
    ///   - defaults: Where it is stored.
    static func forget(accountID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(accountID))
    }

    /// Fetches the profile. A failure keeps the last known one, and an answer from before an edit is dropped.
    func load() async {
        let started = revision
        guard let loaded = try? await backend.profile(), started == revision else { return }
        keep(loaded)
    }

    /// Shows a profile that was just saved.
    ///
    /// - Parameter saved: The profile as the API now has it.
    func show(_ saved: AccountProfile) {
        revision += 1
        keep(saved)
    }

    private func keep(_ current: AccountProfile) {
        profile = current
        isCurrent = true
        if let key, let data = try? JSONEncoder().encode(current) { defaults.set(data, forKey: key) }
    }

    private static func key(_ accountID: String) -> String {
        keyPrefix + accountID.lowercased()
    }
}
