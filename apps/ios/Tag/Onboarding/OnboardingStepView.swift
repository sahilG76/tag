import APIClient
import DesignTokens
import SwiftUI

/// The screen for the onboarding step the session is on.
struct OnboardingStepView: View {
    let step: Components.Schemas.OnboardingStep
    let backend: any AccountBackend
    let friends: any FriendRequestsBackend

    var body: some View {
        switch OnboardingScreen(step: step) {
        case .makeProfile:
            MakeProfileView(backend: backend)
        case .pickTaste:
            PickTasteView(backend: backend)
        case .addFriends:
            AddFriendsView(backend: backend, friends: friends)
        case nil:
            EmptyView()
        }
    }
}

extension Components.Schemas.OnboardingStep {
    /// The step's screen, named as in `docs/feature-map.md`.
    var screenName: String {
        switch self {
        case .profile: "Make your profile"
        case .phone: "Phone"
        case .taste: "Pick your taste"
        case .friends: "Add friends"
        case .done: "Empty profile"
        }
    }
}

/// The onboarding screens a person goes through, in order. The header's "N of M" counts these.
enum OnboardingScreen: CaseIterable {
    case makeProfile
    case pickTaste
    case addFriends

    /// The screen that shows a step, or `nil` once onboarding is done.
    ///
    /// Phone has no screen yet, so it shows Pick your taste, the next required step.
    /// - Parameter step: The step the account is on.
    init?(step: Components.Schemas.OnboardingStep) {
        switch step {
        case .profile: self = .makeProfile
        case .phone, .taste: self = .pickTaste
        case .friends: self = .addFriends
        case .done: return nil
        }
    }

    /// How many screens there are.
    static var total: Int { allCases.count }

    /// The screen's place in `allCases`, starting at 1.
    var position: Int { Self.allCases.prefix { $0 != self }.count + 1 }

    /// The header's counter, e.g. "1 of 3".
    var counterText: String { "\(position) of \(Self.total)" }
}

/// The top of every onboarding step: Back, the progress bar and "N of M", then the title and its line.
struct OnboardingHeader: View {
    let screen: OnboardingScreen
    let title: String
    let message: String
    var back: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space6) {
            HStack(spacing: Theme.Spacing.space3) {
                if let back {
                    Button(action: back) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Theme.colors.text)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, -12)
                    .accessibilityLabel("Back")
                }
                ProgressView(value: Double(screen.position), total: Double(OnboardingScreen.total))
                    .progressViewStyle(OnboardingProgressStyle())
                Text(screen.counterText)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            .frame(minHeight: 44)
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                Text(title)
                    .font(.custom(Theme.Typography.family, size: 30).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(.custom(Theme.Typography.family, size: 14))
                    .foregroundStyle(Theme.colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.top, Theme.Spacing.space4)
    }
}

private struct OnboardingProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { proxy in
            Capsule()
                .fill(Theme.colors.line)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Theme.colors.text)
                        .frame(width: proxy.size.width * (configuration.fractionCompleted ?? 0))
                }
        }
        .frame(height: 4)
    }
}

/// The lavender pill every onboarding step continues with. Disabled, it turns gray.
struct OnboardingPrimaryButton: View {
    let title: String
    var isEnabled = true
    var isWorking = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(isWorking ? 0 : 1)
                if isWorking { ProgressView().tint(Theme.colors.ink) }
            }
            .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
            .foregroundStyle(isEnabled ? Theme.colors.ink : Theme.colors.muted)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(isEnabled ? Theme.colors.lavender : Theme.colors.lineStrong, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isWorking)
    }
}

/// Red inline error copy.
struct InlineError: View {
    let message: String

    var body: some View {
        Text(message)
            .font(Theme.Typography.caption.font)
            .foregroundStyle(Theme.colors.redText)
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
    }
}

#Preview {
    OnboardingHeader(screen: .makeProfile, title: "Make your profile", message: "This is how friends will find and recognize you.")
        .background(Theme.colors.ground)
}
