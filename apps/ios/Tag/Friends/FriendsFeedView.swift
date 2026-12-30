import DesignTokens
import SwiftUI

/// The Friends tab's root: the Friends feed and the friends' profiles, boards and products it opens.
struct FriendsFeedView: View {
    @Environment(APIStore.self) private var api

    var body: some View {
        FriendsScreen(backend: APIFriendsBackend(client: api.client))
            .id(api.environment.baseURL)
    }
}

/// What the Friends tab opens over the feed.
enum FriendsRoute: Hashable {
    case friends
    case profile(Friend)
    case board(FriendBoardName, owner: Friend)
    case product(ProductCard, from: FriendContext)
    case requests
    case addFriends
}

/// The Friends feed over a given API: a card per friend and per shared board, with its loading, empty and error states.
///
/// The feed is read again when the app comes back from the background and on pull to refresh, and counts as seen once
/// its cards are on screen.
struct FriendsScreen: View {
    private let backend: any FriendsBackend & FriendRequestsBackend

    @Environment(TagStore.self) private var tags
    @Environment(AccountStore.self) private var account
    @Environment(FriendsListModel.self) private var friends
    @Environment(\.scenePhase) private var scenePhase
    @State private var feed: FriendsFeedModel
    @State private var requests: FriendRequestsModel
    @State private var path = NavigationPath()
    @State private var isTabShowing = false
    @State private var position = ScrollPosition(idType: String.self)
    @State private var isAtTop = true
    @State private var visibleHeight: CGFloat = 0

    /// - Parameter backend: The friends API.
    init(backend: any FriendsBackend & FriendRequestsBackend) {
        self.backend = backend
        _feed = State(initialValue: FriendsFeedModel(backend: backend))
        _requests = State(initialValue: FriendRequestsModel(backend: backend))
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .floatingControls { friendsButton }
                .background(Theme.colors.ground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: FriendsRoute.self, destination: destination)
        }
        .task { await requests.load(quietly: true) }
        .task { await friends.load(quietly: true) }
        .task { if feed.phase != .loaded { await feed.refresh(quietly: true) } }
        .task(id: seenKey) { await feed.markSeen(asOf: seenKey) }
        .task { if !account.isCurrent { await account.load() } }
        .onAppear {
            isTabShowing = true
            Analytics.capture(.feedOpened)
        }
        .onDisappear { isTabShowing = false }
        .onReturnFromBackground {
            Task { await feed.refresh(quietly: true) }
            Task { await requests.load(quietly: true) }
            Task { await friends.load(quietly: true) }
        }
        .onChange(of: requests.friendshipCount) {
            Task { await feed.refresh(quietly: true) }
            Task { await friends.load(quietly: true) }
        }
        .postingToasts(feed.toast, to: tags)
        .postingToasts(requests.toast, to: tags)
    }

    /// The feed's time while the feed is in front of the viewer, else `nil`.
    private var seenKey: Date? {
        isTabShowing && path.isEmpty && scenePhase == .active && feed.phase == .loaded ? feed.asOf : nil
    }

    @ViewBuilder private func destination(_ route: FriendsRoute) -> some View {
        switch route {
        case .friends:
            FriendsListView(friends: friends, requests: requests, backend: backend) {
                path.append(FriendsRoute.profile($0))
            } unfriended: {
                forget($0)
            }
        case .profile(let friend):
            FriendProfileView(friend: friend, backend: backend) { forget(friend) }
        case .board(let board, let owner):
            FriendBoardView(board: board, owner: owner, backend: backend) {
                Task { await feed.forget(boardID: board.id) }
            }
        case .product(let product, let context):
            FriendTagDetailView(product: product, context: context, backend: backend) {
                Task { await feed.forget(boardID: context.board.id) }
            }
        case .requests:
            FriendRequestsView(requests: requests)
        case .addFriends:
            FindFriendsView(backend: backend, requests: requests)
        }
    }

    /// Takes someone who is no longer a friend out of the feed, the friends list and its count at once.
    private func forget(_ friend: Friend) {
        Task { await feed.forget(friendID: friend.id) }
        Task { await friends.forget(friendID: friend.id) }
    }

    private var title: some View {
        TitleRow {
            Text("Friends")
                .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
        } controls: {
            friendsButton
        }
        .padding(.leading, FeedLayout.margin)
        .padding(.trailing, Theme.Spacing.space4)
        .padding(.bottom, Theme.Spacing.space3)
    }

    /// Opens the friends list: the friends icon with a dot while requests wait.
    private var friendsButton: some View {
        NavigationLink(value: FriendsRoute.friends) {
            Image(systemName: "person.2")
                .font(.system(size: 19, weight: .medium))
                .overlay(alignment: .topTrailing) {
                    if !requests.incoming.isEmpty {
                        Circle()
                            .fill(Theme.colors.oliveText)
                            .frame(width: 9, height: 9)
                            .padding(2)
                            .background(Theme.colors.ground, in: .circle)
                            .offset(x: 5, y: -5)
                    }
                }
                .foregroundStyle(Theme.colors.text)
                .padding(.horizontal, Theme.Spacing.space2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.capsule)
                .glassControl(in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(
            [
                "Your friends",
                friends.friends.isEmpty ? nil : "\(friends.friends.count)",
                requests.incoming.isEmpty ? nil : requests.incomingLabel,
            ]
            .compactMap(\.self).joined(separator: ", ")
        )
    }

    @ViewBuilder private var content: some View {
        switch feed.phase {
        case .loading:
            VStack(spacing: 0) {
                title
                FeedPlaceholder()
            }
        case .failed:
            VStack(spacing: 0) {
                title
                ProfileMessage(title: "Couldn't load your feed", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await feed.refresh() }
                }
            }
        case .loaded:
            ScrollView {
                if feed.cards.isEmpty, !feed.hasFriends {
                    quietPage
                } else {
                    title
                    if feed.cards.isEmpty {
                        ProfileMessage(
                            title: "Your friends haven't tagged anything yet",
                            message: "When they add Tags to a board friends can see, they show up here.",
                            actionTitle: nil, action: nil
                        )
                        .padding(.horizontal, Theme.Spacing.space4)
                        .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
                    } else {
                        cards
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { visibleHeight = $0 }
            .scrollPosition($position, anchor: .top)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 1 } action: { _, atTop in
                isAtTop = atTop
                feed.setAtTop(atTop)
            }
            .onChange(of: feed.cards.first?.id) {
                if isAtTop { position.scrollTo(edge: .top) }
            }
            .tagRefreshable {
                await Task {
                    async let lists: Void = requests.load(quietly: true)
                    async let everyone: Void = friends.load(quietly: true)
                    await feed.refresh()
                    await everyone
                    await lists
                }.value
            }
        }
    }

    /// The page with no friends yet: the title, and the quiet feed centered in the rest of the screen, or scrolling when it is taller.
    private var quietPage: some View {
        VStack(spacing: 0) {
            title
            VStack(spacing: 14) {
                QuietFeed(username: account.profile?.username)
                    .padding(.bottom, requests.outgoing.isEmpty ? 0 : Theme.Spacing.space3)
                ForEach(requests.outgoing) { PendingRequestRow(user: $0.user) }
            }
            .padding(.horizontal, Theme.Spacing.space6)
            .padding(.bottom, Theme.Spacing.space4)
            .frame(maxHeight: .infinity)
        }
        .frame(minHeight: visibleHeight)
    }

    private var cards: some View {
        LazyVStack(spacing: FeedLayout.cardSpacing) {
            ForEach(feed.cards) { card in
                FeedCardView(card: card)
                    .onAppear {
                        guard card.id == feed.cards.last?.id, !feed.loadMoreFailed else { return }
                        Task { await feed.loadMore() }
                    }
            }
            if feed.loadMoreFailed {
                VStack(spacing: Theme.Spacing.space2) {
                    Text("Couldn't load more")
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                    Button("Retry") { Task { await feed.loadMore() } }
                        .buttonStyle(.bordered)
                        .tint(Theme.colors.lavender)
                }
            } else if feed.hasMore {
                ProgressView()
                    .tint(Theme.colors.muted)
                    .frame(minHeight: 44)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible { Task { await feed.loadMore() } }
                    }
                    .id(feed.pageID)
            }
        }
        .scrollTargetLayout()
        .padding(.bottom, 96)
    }
}

/// The empty feed with no friends yet: "Your feed is quiet" and the viewer's username to pass on.
private struct QuietFeed: View {
    let username: String?

    @State private var copied = false

    var body: some View {
        VStack(spacing: Theme.Spacing.space3) {
            ZStack(alignment: .topLeading) {
                tile(Theme.colors.surfaceRaised).rotationEffect(.degrees(-8)).offset(x: 8, y: 14)
                tile(Theme.colors.lavender).rotationEffect(.degrees(4)).offset(x: 48)
                tile(Theme.colors.surfaceRaised).rotationEffect(.degrees(-2)).offset(x: 88, y: 18)
            }
            .frame(width: 150, height: 96, alignment: .topLeading)
            .accessibilityHidden(true)
            Text("Your feed is quiet")
                .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Tag is better with friends. Invite a few and you'll see what they're tagging here.")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            if let username { usernameRow(username) }
            NavigationLink(value: FriendsRoute.addFriends) {
                Text("Find friends by username")
                    .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, Theme.Spacing.space2)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .overlay { Capsule().strokeBorder(Theme.colors.text, lineWidth: 1.5) }
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
    }

    private func tile(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 10).fill(color).frame(width: 56, height: 74)
    }

    private func usernameRow(_ username: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Your username")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
                Text("@\(username)")
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(copied ? "Copied" : "Copy") {
                UIPasteboard.general.string = "@\(username)"
                copied = true
            }
            .buttonStyle(.plain)
            .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .padding(.horizontal, 14)
            .padding(.vertical, Theme.Spacing.space1)
            .frame(minHeight: 36)
            .overlay { Capsule().strokeBorder(Theme.colors.lineStrong) }
            .frame(minHeight: 44)
            .contentShape(.capsule)
            .sensoryFeedback(.success, trigger: copied) { _, now in now }
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, Theme.Spacing.space2)
        .background(Theme.colors.surface, in: .rect(cornerRadius: Theme.Radius.md))
        .padding(.top, 6)
    }
}

/// Someone who hasn't answered the viewer's request, under the empty feed.
private struct PendingRequestRow: View {
    let user: Friend

    var body: some View {
        HStack(spacing: 10) {
            ProfileAvatar(name: user.name, photoKey: user.photoKey, size: 32)
            Text("\(Text(user.name).bold()) hasn't accepted yet")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Requested")
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, Theme.Spacing.space3)
        .background(Theme.colors.surface, in: .rect(cornerRadius: Theme.Radius.md))
        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.line) }
        .accessibilityElement(children: .combine)
    }
}

/// Feed cards' shapes while the feed loads.
private struct FeedPlaceholder: View {
    var body: some View {
        ScrollView {
            VStack(spacing: FeedLayout.cardSpacing) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Circle().frame(width: 36, height: 36)
                            RoundedRectangle(cornerRadius: 4).frame(width: 140, height: 12)
                        }
                        .frame(minHeight: 44)
                        .padding(.leading, FeedLayout.margin)
                        ScrollView(.horizontal) {
                            HStack(spacing: PhotoGrid.gap) {
                                ForEach(0..<3, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: PhotoGrid.feedRadius)
                                        .frame(width: FeedLayout.photoSize.width, height: FeedLayout.photoSize.height)
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                    .foregroundStyle(Theme.colors.surfaceRaised)
                }
            }
        }
        .scrollDisabled(true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading your feed")
    }
}

#Preview {
    let api = APIStore()
    let tags = TagStore.live(api: api, accountID: nil)
    FriendsFeedView()
        .environment(api)
        .environment(AccountStore(backend: APIAccountBackend(api: api)))
        .environment(FriendsListModel(backend: APIFriendsBackend(client: api.client)))
        .environment(tags)
        .preferredColorScheme(.dark)
}
