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

    private(set) var phase: Phase = .restoring
    private(set) var isSigningIn = false
    private(set) var signInError: String?

    @ObservationIgnored private let backend: any SessionBackend
    @ObservationIgnored private let identify: @MainActor (UUID) -> Void

    /// - Parameters:
    ///   - backend: The sign-in and `GET /v1/me` calls.
    ///   - identify: Links analytics to the signed-in user id.
    init(backend: any SessionBackend, identify: @escaping @MainActor (UUID) -> Void = Analytics.identify(userID:)) {
        self.backend = backend
        self.identify = identify
    }

    /// Resumes the stored session, if any: Welcome without one, the first incomplete step or the tabs with one.
    /// A session the API no longer accepts is forgotten.
    func restore() async {
        guard backend.tokens.read() != nil else {
            phase = .signedOut
            return
        }
        phase = .restoring
        await route(onFailure: .unreachable)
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
        await route(onFailure: .signedOut)
        if phase == .signedOut { signInError = Self.signInFailedMessage }
    }

    private func route(onFailure fallback: Phase) async {
        do {
            switch try await backend.currentUser() {
            case .user(let id, let step):
                identify(id)
                phase = .signedIn(onboardingStep: step)
            case .unauthorized:
                backend.tokens.delete()
                phase = .signedOut
            }
        } catch {
            if fallback == .signedOut { backend.tokens.delete() }
            phase = fallback
        }
    }
}
