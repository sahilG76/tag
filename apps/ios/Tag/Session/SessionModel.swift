import APIClient
import Foundation
import Observation

/// Whether someone is signed in and where they land: Welcome, the first incomplete onboarding step, or the tabs.
@MainActor
@Observable
final class SessionModel {
    /// Where the app is in restoring or starting a session.
    enum Phase: Equatable {
        case restoring
        case signedOut
        /// A stored session couldn't be checked, e.g. offline. Retry with ``SessionModel/restore()``.
        case unreachable
        /// Signed in. `.done` means onboarding is finished.
        case signedIn(onboardingStep: Components.Schemas.OnboardingStep)
    }

    /// Red inline copy under the sign-in buttons when sign-in fails.
    static let signInFailedMessage = "Couldn't sign in. Try again."
    /// Red inline copy in the Delete account sheet when the API keeps the account.
    static let deleteAccountFailedMessage = "Couldn't delete your account. Try again."
    /// How long the tabs wait for ``hasFriends`` once the session is confirmed.
    static let friendsWait: Duration = .seconds(1)

    private(set) var phase: Phase = .restoring {
        didSet {
            if case .signedIn = phase { return }
            userID = nil
            if phase == .signedOut { forgetProfile() }
        }
    }
    /// The signed-in account's id, known once the session is confirmed; `nil` in every other phase.
    private(set) var userID: UUID?
    /// Whether the account had friends when the session was confirmed, known before the tabs show. `false` when the
    /// API didn't say within ``friendsWait``, and during onboarding.
    private(set) var hasFriends = false
    private(set) var isSigningIn = false
    private(set) var signInError: String?
    private(set) var isDeletingAccount = false
    private(set) var deleteAccountError: String?

    @ObservationIgnored private let backend: any SessionBackend
    @ObservationIgnored private let friendsWait: Duration
    @ObservationIgnored private let identify: @MainActor (UUID) -> Void
    @ObservationIgnored private let resetAnalytics: @MainActor () -> Void
    @ObservationIgnored private let forgetAccount: @MainActor (UUID) -> Void
    @ObservationIgnored private let forgetProfile: @MainActor () -> Void

    /// - Parameters:
    ///   - backend: The sign-in and `GET /v1/me` calls.
    ///   - friendsWait: How long the tabs wait for the friends answer once the session is confirmed.
    ///   - identify: Links analytics to the signed-in user id.
    ///   - resetAnalytics: Starts a new anonymous analytics identity when the session is forgotten.
    ///   - forgetAccount: Clears what this device keeps for an account once it is deleted.
    ///   - forgetProfile: Clears the stored profile each time the app becomes signed out, whatever ended the session.
    init(
        backend: any SessionBackend,
        friendsWait: Duration = SessionModel.friendsWait,
        identify: @escaping @MainActor (UUID) -> Void = Analytics.identify(userID:),
        resetAnalytics: @escaping @MainActor () -> Void = Analytics.reset,
        forgetAccount: @escaping @MainActor (UUID) -> Void = {
            RecentSearches.forget(accountID: $0.uuidString)
            RecentlyViewed.forget(accountID: $0.uuidString)
        },
        forgetProfile: @escaping @MainActor () -> Void = { AccountStore.forgetAll() }
    ) {
        self.backend = backend
        self.friendsWait = friendsWait
        self.identify = identify
        self.resetAnalytics = resetAnalytics
        self.forgetAccount = forgetAccount
        self.forgetProfile = forgetProfile
    }

    /// Resumes the stored session, if any: Welcome without one, the first incomplete step or the tabs with one.
    ///
    /// Only a `401` forgets the session. Any other failure keeps it and shows ``Phase/unreachable``, and a
    /// cancelled restore leaves the phase as it is.
    func restore() async {
        guard backend.tokens.read() != nil else {
            phase = .signedOut
            return
        }
        phase = .restoring
        await route()
    }

    /// Runs a provider's sign-in, exchanges its ID token for a session and keeps the token in the Keychain.
    ///
    /// Cancelling the provider's sheet stays on Welcome with no error.
    ///
    /// - Parameter credential: Presents the provider's sign-in and returns its ID token, or `nil` when cancelled.
    func signIn(with credential: () async throws -> ProviderCredential?) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        signInError = nil
        defer { isSigningIn = false }
        do {
            guard let credential = try await credential() else { return }
            let token = try await backend.exchange(credential)
            try backend.tokens.save(token)
        } catch {
            if !TagAPI.isCancellation(error) { signInError = Self.signInFailedMessage }
            return
        }
        await route()
        if phase == .signedOut, !Task.isCancelled { signInError = Self.signInFailedMessage }
    }

    /// Forgets the session when the API rejected the token that is still stored, and shows Welcome.
    /// A token that was already replaced or forgotten is ignored.
    ///
    /// - Parameter token: The bearer token a request was answered `401` with.
    func tokenRejected(_ token: String) {
        guard backend.tokens.read() == token else { return }
        forgetSession()
    }

    /// Forgets the session on this device and shows Welcome, then ends it on the server. A failed server call
    /// still leaves the device signed out.
    func signOut() async {
        guard let token = backend.tokens.read() else { return }
        forgetSession()
        try? await backend.signOut(token: token)
    }

    /// Deletes the account with `DELETE /v1/me` and shows Welcome. When the API keeps the account, the session stays
    /// and ``deleteAccountError`` is set.
    func deleteAccount() async {
        guard !isDeletingAccount else { return }
        isDeletingAccount = true
        deleteAccountError = nil
        defer { isDeletingAccount = false }
        do {
            switch try await backend.deleteAccount() {
            case .deleted, .unauthorized:
                if let userID { forgetAccount(userID) }
                if backend.tokens.read() != nil {
                    forgetSession()
                } else {
                    phase = .signedOut
                }
            case .refused:
                deleteAccountError = Self.deleteAccountFailedMessage
            }
        } catch {
            if !TagAPI.isCancellation(error) { deleteAccountError = Self.deleteAccountFailedMessage }
        }
    }

    /// Clears the Delete account sheet's error when the sheet closes.
    func clearDeleteAccountError() {
        deleteAccountError = nil
    }

    /// Shows another onboarding step, or the tabs for `.done`, after a step was saved or Back was tapped.
    /// Does nothing unless signed in.
    ///
    /// - Parameter step: The step to show.
    func showOnboardingStep(_ step: Components.Schemas.OnboardingStep) {
        guard case .signedIn = phase else { return }
        phase = .signedIn(onboardingStep: step)
    }

    private func route() async {
        let friends = Task { (try? await backend.hasFriends()) ?? false }
        defer { friends.cancel() }
        do {
            let user = try await backend.currentUser()
            guard !Task.isCancelled else { return }
            switch user {
            case .user(let id, let step):
                let isFriendly = step == .done ? await answer(of: friends) : false
                guard !Task.isCancelled, backend.tokens.read() != nil else { return }
                identify(id)
                userID = id
                hasFriends = isFriendly
                phase = .signedIn(onboardingStep: step)
            case .unauthorized:
                if backend.tokens.read() != nil {
                    forgetSession()
                } else {
                    phase = .signedOut
                }
            }
        } catch {
            guard !Task.isCancelled, !TagAPI.isCancellation(error) else { return }
            phase = .unreachable
        }
    }

    private func answer(of friends: Task<Bool, Never>) async -> Bool {
        let limit = Task {
            try await Task.sleep(for: friendsWait)
            friends.cancel()
        }
        defer { limit.cancel() }
        return await friends.value
    }

    private func forgetSession() {
        backend.tokens.delete()
        resetAnalytics()
        phase = .signedOut
    }
}
