import Foundation
import Observation

/// The signed-in person's own profile, shared by every screen that shows it, so a saved edit shows everywhere at once.
///
/// The last known profile is kept on this device while the person is signed in, so it still shows when it can't be loaded.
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
    @ObservationIgnored private let isSignedIn: @MainActor () -> Bool
    @ObservationIgnored private var revision = 0

    /// - Parameters:
    ///   - backend: The profile calls.
    ///   - accountID: The signed-in account, or `nil` to keep the profile only while the app is open.
    ///   - defaults: Where the profile is stored.
    ///   - isSignedIn: Whether the account is still signed in, so an answer that arrives after sign-out isn't stored.
    init(
        backend: any AccountBackend,
        accountID: String? = nil,
        defaults: UserDefaults = .standard,
        isSignedIn: @escaping @MainActor () -> Bool = { true }
    ) {
        self.backend = backend
        self.defaults = defaults
        self.isSignedIn = isSignedIn
        key = accountID.map { Self.keyPrefix + $0.lowercased() }
        profile = key.flatMap { defaults.data(forKey: $0) }
            .flatMap { try? JSONDecoder().decode(AccountProfile.self, from: $0) }
    }

    /// Forgets every profile stored on this device, once nobody is signed in.
    ///
    /// - Parameter defaults: Where they are stored.
    static func forgetAll(defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(keyPrefix) {
            defaults.removeObject(forKey: key)
        }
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
        if let key, isSignedIn(), let data = try? JSONEncoder().encode(current) { defaults.set(data, forKey: key) }
    }
}
