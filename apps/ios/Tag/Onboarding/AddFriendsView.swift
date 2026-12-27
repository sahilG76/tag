import DesignTokens
import SwiftUI

/// Add friends (4 of 4): whoever invited the viewer, username search and the invite link, then Continue with or without requests sent.
struct AddFriendsView: View {
    @Environment(SessionModel.self) private var session
    @State private var model: AddFriendsModel
    @State private var requests: FriendRequestsModel
    @State private var search: PeopleSearchModel
    @State private var inviter: InviterModel
    private let friends: any FriendRequestsBackend

    /// - Parameters:
    ///   - backend: The onboarding calls.
    ///   - friends: The friend request and invite API.
    ///   - invite: The invite the app was opened with.
    init(backend: any AccountBackend, friends: any FriendRequestsBackend, invite: ReceivedInvite) {
        self.friends = friends
        let requests = FriendRequestsModel(backend: friends)
        _model = State(initialValue: AddFriendsModel(backend: backend))
        _requests = State(initialValue: requests)
        _search = State(initialValue: PeopleSearchModel(backend: friends, requests: requests))
        _inviter = State(initialValue: InviterModel(invite: invite, backend: friends, requests: requests))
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
                if let person = inviter.inviter {
                    PersonRow(name: person.name, photoKey: person.photoKey, detail: "Invited you") {
                        ConnectionButton(name: person.name, connection: inviter.connection, isBusy: inviter.isBusy) {
                            Task { await inviter.act() }
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.space6)
                    .padding(.top, Theme.Spacing.space4)
                }
                PeopleSearchView(search: search, requests: requests, backend: friends)
                VStack(spacing: Theme.Spacing.space2) {
                    if requests.outgoing.isEmpty, !requests.hasFriends {
                        Text("Your Friends feed stays empty until someone accepts.")
                            .font(.custom(Theme.Typography.family, size: 13))
                            .foregroundStyle(Theme.colors.muted)
                            .multilineTextAlignment(.center)
                            .padding(.bottom, Theme.Spacing.space1)
                    }
                    if let error = model.error { InlineError(message: error) }
                    OnboardingPrimaryButton(
                        title: AddFriendsModel.continueTitle(sent: requests.outgoing.count, hasFriend: requests.hasFriends),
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
        .task { await requests.checkFriends() }
        .task(id: inviter.code) { await inviter.load() }
        .onChange(of: requests.toast) { _, toast in model.requestsChanged(toast) }
    }
}
