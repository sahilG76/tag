import Foundation
import Observation

/// The invite this device was opened with, kept through sign-in and relaunches until onboarding is done.
@MainActor
@Observable
final class ReceivedInvite {
    static let storageKey = "invite.received"

    /// The invite's code, or `nil` without an invite.
    private(set) var code: String?
    /// The inviter's account, known once the viewer has asked them.
    var user: Friend?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let base: URL?

    /// - Parameters:
    ///   - defaults: Where the code is kept.
    ///   - base: The web app's origin, whose `/i/` links count as invites.
    init(defaults: UserDefaults = .standard, base: URL? = BoardLink.webBaseURL) {
        self.defaults = defaults
        self.base = base
        code = defaults.string(forKey: Self.storageKey)
    }

    /// Keeps the code of an invite link; other URLs leave it as it is.
    ///
    /// - Parameter url: A URL the app was opened with.
    func receive(_ url: URL) {
        guard let new = InviteLink.code(in: url, base: base), new != code else { return }
        code = new
        user = nil
        defaults.set(new, forKey: Self.storageKey)
    }

    /// Forgets the invite.
    func clear() {
        code = nil
        user = nil
        defaults.removeObject(forKey: Self.storageKey)
    }
}
