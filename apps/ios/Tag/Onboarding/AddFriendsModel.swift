import Foundation
import Observation

/// Add friends, skip only until friend requests exist: finishing onboarding without friends.
@MainActor
@Observable
final class AddFriendsModel {
    /// Red inline copy when finishing fails.
    static let saveFailedMessage = "Couldn't continue. Try again."

    private(set) var isSaving = false
    private(set) var saveError: String?

    @ObservationIgnored private let backend: any AccountBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent, [String: String]) -> Void

    /// - Parameters:
    ///   - backend: The onboarding calls.
    ///   - capture: Sends an analytics event.
    init(
        backend: any AccountBackend,
        capture: @escaping @MainActor (AnalyticsEvent, [String: String]) -> Void = { Analytics.capture($0, properties: $1) }
    ) {
        self.backend = backend
        self.capture = capture
    }

    /// Marks onboarding done.
    ///
    /// - Returns: `true` when saved; otherwise the screen shows why.
    func skip() async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await backend.setOnboardingStep(.done)
        } catch {
            if !Task.isCancelled { saveError = Self.saveFailedMessage }
            return false
        }
        capture(.onboardingStepCompleted, ["step": "friends"])
        return true
    }
}
