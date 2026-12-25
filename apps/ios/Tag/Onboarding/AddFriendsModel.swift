import Foundation
import Observation

/// Add friends: finishing onboarding, with or without requests sent.
@MainActor
@Observable
final class AddFriendsModel {
    /// Red inline copy when finishing fails.
    static let saveFailedMessage = "Couldn't continue. Try again."

    private(set) var isSaving = false
    /// The newest failure, of a request or of finishing. Trying anything again clears it.
    private(set) var error: String?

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

    /// The button's title: how many requests are out, or that the viewer goes on alone.
    ///
    /// - Parameters:
    ///   - sent: Requests that show as Requested.
    ///   - hasFriend: Whether the viewer already has a friend.
    static func continueTitle(sent: Int, hasFriend: Bool) -> String {
        switch sent {
        case 0: hasFriend ? "Continue" : "Continue without friends"
        case 1: "Continue · 1 request sent"
        default: "Continue · \(sent) requests sent"
        }
    }

    /// Shows a failed request inline, since toasts belong to the tabs.
    ///
    /// - Parameter toast: The requests' latest toast, or `nil` once another request is on its way.
    func requestsChanged(_ toast: TagStore.Toast?) {
        error = toast?.kind == .failure ? toast?.message : nil
    }

    /// Marks onboarding done.
    ///
    /// - Returns: `true` when saved; otherwise the screen shows why.
    func finish() async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        error = nil
        defer { isSaving = false }
        do {
            try await backend.setOnboardingStep(.done)
        } catch {
            if !Task.isCancelled { self.error = Self.saveFailedMessage }
            return false
        }
        capture(.onboardingStepCompleted, ["step": "friends"])
        return true
    }
}
