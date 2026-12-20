import APIClient
import DesignTokens
import SwiftUI

/// An onboarding step that isn't built yet: its name and position, so the router's landing spot is visible.
struct OnboardingStepView: View {
    let step: Components.Schemas.OnboardingStep

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: Theme.Spacing.space2) {
                if let position = step.position {
                    Text("\(position) of 4")
                        .font(Theme.Typography.overline.font)
                        .foregroundStyle(Theme.colors.muted)
                }
                Text(step.screenName)
                    .font(Theme.Typography.title.font)
                    .foregroundStyle(Theme.colors.text)
                Text("Coming soon.")
                    .font(Theme.Typography.body.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            .padding(Theme.Spacing.space6)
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

    /// The step's place in "N of 4", or `nil` once onboarding is done.
    var position: Int? {
        switch self {
        case .profile: 1
        case .phone: 2
        case .taste: 3
        case .friends: 4
        case .done: nil
        }
    }
}

#Preview {
    OnboardingStepView(step: .profile)
}
