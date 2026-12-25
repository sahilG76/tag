import DesignTokens
import SwiftUI

/// Friend requests: who asked the viewer, with Accept and Decline. A decline is never told to the sender.
struct FriendRequestsView: View {
    let requests: FriendRequestsModel

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            content
        }
        .navigationTitle("Friend requests")
        .navigationBarTitleDisplayMode(.inline)
        .task { await requests.load(quietly: true) }
        .onChange(of: scenePhase) { old, new in
            if new == .active, old != .active { Task { await requests.load(quietly: true) } }
        }
    }

    @ViewBuilder private var content: some View {
        switch requests.phase {
        case .loading:
            ProgressView().tint(Theme.colors.muted)
        case .failed:
            ProfileMessage(title: "Couldn't load your requests", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await requests.load() }
            }
        case .loaded:
            ScrollView {
                if requests.incoming.isEmpty {
                    ProfileMessage(
                        title: "No requests right now",
                        message: "When someone adds you, you can answer here.",
                        actionTitle: nil, action: nil
                    )
                    .containerRelativeFrame(.vertical)
                } else {
                    LazyVStack(spacing: Theme.Spacing.space1) {
                        ForEach(requests.incoming) { person in
                            PersonRow(user: person.user) {
                                HStack(spacing: Theme.Spacing.space2) {
                                    PillButton(title: "Decline", isProminent: false) {
                                        Task { await requests.decline(person) }
                                    }
                                    .accessibilityLabel("Decline \(person.user.name)")
                                    PillButton(title: "Accept", isProminent: true) {
                                        Task { await requests.act(on: person) }
                                    }
                                    .accessibilityLabel("Accept \(person.user.name)")
                                }
                            }
                        }
                    }
                    .padding(.top, Theme.Spacing.space3)
                    .padding(.bottom, 96)
                    .animation(.snappy, value: requests.incoming)
                }
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .refreshable { await Task { await requests.load() }.value }
        }
    }
}
