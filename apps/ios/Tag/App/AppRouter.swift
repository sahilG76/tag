import DesignTokens
import SwiftUI

/// Routes on the session: Welcome when signed out, the first incomplete onboarding step, or the tabs once onboarding is done:
/// on Friends for someone who has friends when the app opens, else on Profile.
/// Checks the stored session at launch and whenever the API environment changes.
struct AppRouter: View {
    @Environment(APIStore.self) private var api
    @Environment(SessionModel.self) private var session
    @State private var pendingTab = PendingTab()

    var body: some View {
        content
            #if DEBUG
            .testEnvironment()
            #endif
            .preferredColorScheme(.dark)
            .task(id: api.environment) { await session.restore() }
            .onOpenURL { pendingTab.receive($0) }
    }

    @ViewBuilder private var content: some View {
        #if DEBUG
        if Self.skipsSignInGate {
            RootView(initialTab: pendingTab.tab ?? .explore)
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
            RootView(initialTab: pendingTab.initialTab(hasFriends: session.hasFriends))
        case .signedIn(let step):
            OnboardingStepView(
                step: step, backend: APIAccountBackend(api: api), friends: APIFriendsBackend(client: api.client)
            )
        }
    }
}

/// The tab the latest deep link asked for, kept from any phase until the tabs mount.
struct PendingTab: Equatable {
    private(set) var tab: AppTab?

    /// Keeps the tab a deep link names; other URLs leave it as it is.
    ///
    /// - Parameter url: A URL the app was opened with.
    mutating func receive(_ url: URL) {
        if let tab = AppTab(deepLink: url) { self.tab = tab }
    }

    /// The tab to show first when the tabs mount.
    ///
    /// - Parameter hasFriends: Whether the viewer has friends.
    /// - Returns: The deep link's tab; without one, Friends for someone with friends, else Profile.
    func initialTab(hasFriends: Bool) -> AppTab {
        tab ?? (hasFriends ? .friends : .profile)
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
