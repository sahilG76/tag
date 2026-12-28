import Observation

/// The signed-in person's own profile, shared by every screen that shows it, so a saved edit shows everywhere at once.
@MainActor
@Observable
final class AccountStore {
    /// `nil` until it has loaded.
    private(set) var profile: AccountProfile?

    @ObservationIgnored let backend: any AccountBackend
    @ObservationIgnored private var revision = 0

    /// - Parameter backend: The profile calls.
    init(backend: any AccountBackend) {
        self.backend = backend
    }

    /// Fetches the profile. A failure keeps the one already loaded, and an answer from before an edit is dropped.
    func load() async {
        let started = revision
        guard let loaded = try? await backend.profile(), started == revision else { return }
        profile = loaded
    }

    /// Shows a profile that was just saved.
    ///
    /// - Parameter saved: The profile as the API now has it.
    func show(_ saved: AccountProfile) {
        revision += 1
        profile = saved
    }
}
