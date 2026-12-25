import DesignTokens
import SwiftUI

/// Add friends (4 of 4): username search, then Continue with or without requests sent.
struct AddFriendsView: View {
    @Environment(SessionModel.self) private var session
    @State private var model: AddFriendsModel
    @State private var requests: FriendRequestsModel
    @State private var search: PeopleSearchModel

    /// - Parameters:
    ///   - backend: The onboarding calls.
    ///   - friends: The friend request API.
    init(backend: any AccountBackend, friends: any FriendRequestsBackend) {
        let requests = FriendRequestsModel(backend: friends)
        _model = State(initialValue: AddFriendsModel(backend: backend))
        _requests = State(initialValue: requests)
        _search = State(initialValue: PeopleSearchModel(backend: friends, requests: requests))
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
                PeopleSearchView(search: search, requests: requests)
                VStack(spacing: Theme.Spacing.space2) {
                    if requests.outgoing.isEmpty, requests.acceptedCount == 0 {
                        Text("Your Friends feed stays empty until someone accepts.")
                            .font(.custom(Theme.Typography.family, size: 13))
                            .foregroundStyle(Theme.colors.muted)
                            .multilineTextAlignment(.center)
                            .padding(.bottom, Theme.Spacing.space1)
                    }
                    if let error = model.saveError ?? requestError { InlineError(message: error) }
                    OnboardingPrimaryButton(
                        title: AddFriendsModel.continueTitle(sent: requests.outgoing.count, hasFriend: requests.acceptedCount > 0),
                        isWorking: model.isSaving
                    ) {
                        Task {
                            if await model.finish() { session.showOnboardingStep(.done) }
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.top, Theme.Spacing.space2)
                .padding(.bottom, Theme.Spacing.space4)
            }
        }
        .task { await requests.load(quietly: true) }
    }

    /// Toasts belong to the tabs, so onboarding shows a failed request inline.
    private var requestError: String? {
        requests.toast.flatMap { $0.kind == .failure ? $0.message : nil }
    }
}
