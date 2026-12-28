import DesignTokens
import SwiftUI

/// Friends list: how many friends the viewer has, a search over them, ways to add more, and everyone by name. Each opens
/// their profile, or a sheet to unfriend them.
struct FriendsListView: View {
    let friends: FriendsListModel
    let requests: FriendRequestsModel
    let backend: any FriendsBackend
    /// Opens a friend's profile over the list.
    let openProfile: (Friend) -> Void
    /// Told once someone is no longer a friend.
    let unfriended: (Friend) -> Void

    @Environment(TagStore.self) private var tags
    @State private var search = ""
    @State private var managed: Friend?
    @FocusState private var typing: Bool

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                if !friends.friends.isEmpty {
                    SearchBar(prompt: "Search your friends", text: $search, typing: $typing) { typing = false }
                        .padding(.horizontal, Theme.Spacing.space4)
                        .padding(.vertical, Theme.Spacing.space3)
                }
                list
            }
        }
        .navigationTitle(friends.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await friends.load(quietly: true) }
        .task { await requests.load(quietly: true) }
        .postingToasts(friends.toast, to: tags)
        .sheet(item: $managed) { friend in
            ManageFriendSheet(friend: friend, backend: backend) {
                managed = nil
                openProfile(friend)
            } unfriended: {
                managed = nil
                unfriended(friend)
            }
        }
    }

    private var list: some View {
        let matches = friends.matching(search)
        let isSearching = !friends.friends.isEmpty && !search.trimmingCharacters(in: .whitespaces).isEmpty
        return ScrollView {
            LazyVStack(spacing: 0) {
                if !isSearching || matches.isEmpty {
                    addingCard.padding(.bottom, Theme.Spacing.space2)
                }
                ForEach(matches) { friend in
                    row(friend)
                }
                if matches.isEmpty { message(isSearching: isSearching) }
            }
            .padding(.top, 4)
            .padding(.bottom, 96)
            .animation(.snappy, value: friends.friends)
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
        .tagRefreshable {
            await Task {
                async let lists: Void = requests.load(quietly: true)
                await friends.load()
                await lists
            }.value
        }
    }

    private func row(_ friend: Friend) -> some View {
        HStack(spacing: 0) {
            NavigationLink(value: FriendsRoute.profile(friend)) {
                PersonRow(user: friend) { EmptyView() }
                    .contentShape(.rect)
            }
            .accessibilityHint("Opens their profile")
            Button {
                typing = false
                managed = friend
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Theme.colors.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Manage \(friend.name)")
        }
        .buttonStyle(.plain)
        .padding(.leading, 4)
    }

    @ViewBuilder private func message(isSearching: Bool) -> some View {
        switch friends.phase {
        case .loading:
            ProgressView()
                .tint(Theme.colors.muted)
                .padding(.top, Theme.Spacing.space8)
        case .failed:
            ProfileMessage(title: "Couldn't load your friends", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await friends.load() }
            }
        case .loaded where isSearching:
            ProfileMessage(
                title: "No friends match “\(search.trimmingCharacters(in: .whitespaces))”",
                message: "Check the spelling, or add someone new.",
                actionTitle: nil, action: nil
            )
        case .loaded:
            ProfileMessage(
                title: "No friends yet", message: "Add people you know to see what they're tagging.",
                actionTitle: nil, action: nil
            )
            .containerRelativeFrame(.vertical) { height, _ in height * 0.6 }
        }
    }

    // MARK: - Adding friends

    private var addingCard: some View {
        VStack(spacing: 0) {
            addingRow("Add friends", opening: .addFriends) {
                Image(systemName: "person.badge.plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Theme.colors.text)
            }
            if !requests.incoming.isEmpty {
                Theme.colors.line.frame(height: 1)
                addingRow(requests.incomingLabel, opening: .requests) {
                    Circle()
                        .fill(Theme.colors.oliveText)
                        .frame(width: 8, height: 8)
                }
            }
        }
        .background(Theme.colors.surface, in: .rect(cornerRadius: 16))
    }

    private func addingRow(_ title: String, opening route: FriendsRoute, @ViewBuilder icon: () -> some View) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: Theme.Spacing.space3) {
                icon()
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.colors.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Spacing.space4)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// What the viewer can do about one friend: open their profile, or unfriend them after the confirm.
private struct ManageFriendSheet: View {
    let friend: Friend
    let viewProfile: () -> Void
    /// Told once they're no longer friends.
    let unfriended: () -> Void

    @State private var model: FriendProfileModel
    @State private var confirming = false

    init(friend: Friend, backend: any FriendsBackend, viewProfile: @escaping () -> Void, unfriended: @escaping () -> Void) {
        self.friend = friend
        self.viewProfile = viewProfile
        self.unfriended = unfriended
        _model = State(initialValue: FriendProfileModel(friend: friend, backend: backend))
    }

    var body: some View {
        if confirming {
            UnfriendSheet(model: model, firstName: friend.firstName, unfriended: unfriended)
        } else {
            menu
        }
    }

    private var menu: some View {
        VStack(spacing: Theme.Spacing.space2) {
            PersonRow(user: friend) { EmptyView() }
            Button(action: viewProfile) {
                Text("View profile")
                    .foregroundStyle(Theme.colors.text)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.colors.surfaceRaised, in: .capsule)
                    .contentShape(.capsule)
            }
            Button { confirming = true } label: {
                Text("Unfriend")
                    .foregroundStyle(Theme.colors.redText)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(.capsule)
            }
        }
        .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space3)
        .presentationDetents([.height(230)])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.colors.surface)
        .preferredColorScheme(.dark)
    }
}
