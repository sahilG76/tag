import DesignTokens
import SwiftUI

/// Add friends (4 of 4). Until friend requests exist, it only explains the Friends feed and continues without friends.
struct AddFriendsView: View {
    @Environment(SessionModel.self) private var session
    @State private var model: AddFriendsModel

    init(backend: any AccountBackend) {
        _model = State(initialValue: AddFriendsModel(backend: backend))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                OnboardingHeader(
                    position: 4,
                    title: "Bring your people",
                    message: "Tag is friends-only. You'll see each other's boards once you both accept."
                ) {
                    session.showOnboardingStep(.taste)
                }
                Spacer()
                VStack(spacing: Theme.Spacing.space2) {
                    Text("Your Friends feed stays empty until someone accepts.")
                        .font(.custom(Theme.Typography.family, size: 13))
                        .foregroundStyle(Theme.colors.muted)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, Theme.Spacing.space1)
                    if let error = model.saveError { InlineError(message: error) }
                    OnboardingPrimaryButton(title: "Continue without friends", isWorking: model.isSaving) {
                        Task {
                            if await model.skip() { session.showOnboardingStep(.done) }
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.bottom, Theme.Spacing.space4)
            }
        }
    }
}
