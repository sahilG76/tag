import DesignTokens
import SwiftUI

/// Routes on the session: Welcome when signed out, the first incomplete onboarding step, or the tabs on Profile once onboarding is done.
/// Checks the stored session at launch and whenever the API environment changes.
struct AppRouter: View {
    @Environment(APIStore.self) private var api
    @Environment(SessionModel.self) private var session

    var body: some View {
        content
            .preferredColorScheme(.dark)
            .task(id: api.environment) { await session.restore() }
    }

    @ViewBuilder private var content: some View {
        #if DEBUG
        if Self.skipsSignInGate {
            RootView()
        } else {
            routed
        }
        #else
        routed
        #endif
    }

    #if DEBUG
    /// The launch argument (`-skipSignInGate YES`) that shows the tabs while signed out, for `scripts/verify-ios --signed-out-tabs`.
    static let skipSignInGateKey = "skipSignInGate"

    private static var skipsSignInGate: Bool { UserDefaults.standard.bool(forKey: skipSignInGateKey) }
    #endif

    @ViewBuilder private var routed: some View {
        switch session.phase {
        case .restoring:
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                ProgressView().tint(Theme.colors.muted)
            }
        case .signedOut:
            WelcomeView()
        case .unreachable:
            UnreachableView { Task { await session.restore() } }
        case .signedIn(onboardingStep: .done):
            RootView(initialTab: .profile)
        case .signedIn(let step):
            OnboardingStepView(step: step)
        }
    }
}

private struct UnreachableView: View {
    let retry: () -> Void

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: Theme.Spacing.space3) {
                Text("Can't reach Tag")
                    .font(Theme.Typography.heading.font)
                    .foregroundStyle(Theme.colors.text)
                Text("Check your connection and try again.")
                    .font(Theme.Typography.body.font)
                    .foregroundStyle(Theme.colors.muted)
                Button("Try again", action: retry)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.colors.lavender)
                    .foregroundStyle(Theme.colors.ink)
            }
            .padding(Theme.Spacing.space6)
        }
    }
}
