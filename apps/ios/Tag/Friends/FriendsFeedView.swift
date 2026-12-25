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
    case profile(Friend)
    case board(FriendBoardName, owner: Friend)
    case product(ProductCard, from: FriendContext)
}

/// The Friends feed over a given API: a card per friend and per shared board, with its loading, empty and error states.
///
/// The feed is read again when the app comes back from the background and on pull to refresh, and counts as seen once
/// its cards are on screen.
struct FriendsScreen: View {
    private let backend: any FriendsBackend

    @Environment(APIStore.self) private var api
    @Environment(TagStore.self) private var tags
    @Environment(\.scenePhase) private var scenePhase
    @State private var feed: FriendsFeedModel
    @State private var path = NavigationPath()
    @State private var isTabShowing = false
    @State private var username: String?
    @State private var position = ScrollPosition(idType: String.self)
    @State private var isAtTop = true

    /// - Parameter backend: The friends API.
    init(backend: any FriendsBackend) {
        self.backend = backend
        _feed = State(initialValue: FriendsFeedModel(backend: backend))
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    content
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: FriendsRoute.self, destination: destination)
        }
        .task { if feed.phase != .loaded { await feed.refresh(quietly: true) } }
        .task(id: seenKey) { await feed.markSeen(asOf: seenKey) }
        .task { if let profile = try? await APIAccountBackend(api: api).profile() { username = profile.username } }
        .onAppear {
            isTabShowing = true
            Analytics.capture(.feedOpened)
        }
        .onDisappear { isTabShowing = false }
        .onReturnFromBackground { Task { await feed.refresh(quietly: true) } }
        .postingToasts(feed.toast, to: tags)
    }

    /// The feed's time while the feed is in front of the viewer, else `nil`.
    private var seenKey: Date? {
        isTabShowing && path.isEmpty && scenePhase == .active && feed.phase == .loaded ? feed.asOf : nil
    }

    @ViewBuilder private func destination(_ route: FriendsRoute) -> some View {
        switch route {
        case .profile(let friend):
            FriendProfileView(friend: friend, backend: backend) {
                Task { await feed.forget(friendID: friend.id) }
            }
        case .board(let board, let owner):
            FriendBoardView(board: board, owner: owner, backend: backend) {
                Task { await feed.forget(boardID: board.id) }
            }
        case .product(let product, let context):
            FriendTagDetailView(product: product, context: context, backend: backend) {
                Task { await feed.forget(boardID: context.board.id) }
            }
        }
    }

    private var header: some View {
        Text("Friends")
            .font(.custom(Theme.Typography.family, size: 28).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.space6)
            .padding(.top, Theme.Spacing.space6)
            .padding(.bottom, Theme.Spacing.space4)
    }

    @ViewBuilder private var content: some View {
        switch feed.phase {
        case .loading:
            FeedPlaceholder()
        case .failed:
            ProfileMessage(title: "Couldn't load your feed", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await feed.refresh() }
            }
        case .loaded:
            ScrollView {
                if !feed.cards.isEmpty {
                    cards
                } else if feed.hasFriends {
                    ProfileMessage(
                        title: "Your friends haven't tagged anything yet",
                        message: "When they add Tags to a board friends can see, they show up here.",
                        actionTitle: nil, action: nil
                    )
                    .containerRelativeFrame(.vertical)
                } else {
                    QuietFeedCard(username: username)
                }
            }
            .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
            .scrollPosition($position, anchor: .top)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 1 } action: { _, atTop in
                isAtTop = atTop
                feed.setAtTop(atTop)
            }
            .onChange(of: feed.cards.first?.id) {
                if isAtTop { position.scrollTo(edge: .top) }
            }
            .refreshable { await Task { await feed.refresh() }.value }
        }
    }

    private var cards: some View {
        LazyVStack(spacing: Theme.Spacing.space3) {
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
private struct QuietFeedCard: View {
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
                .accessibilityAddTraits(.isHeader)
            Text("Tag is better with friends. Invite a few and you'll see what they're tagging here.")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            if let username { usernameRow(username) }
        }
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity)
        .background(Theme.colors.surface, in: .rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.colors.line) }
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
            .frame(height: 36)
            .background(Theme.colors.surface, in: .capsule)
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
        .background(Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
        .padding(.top, 6)
    }
}

/// Feed cards' shapes while the feed loads.
private struct FeedPlaceholder: View {
    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space3) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(spacing: Theme.Spacing.space3) {
                        HStack(spacing: 10) {
                            Circle().frame(width: 36, height: 36)
                            RoundedRectangle(cornerRadius: 4).frame(width: 140, height: 12)
                            Spacer()
                        }
                        HStack(spacing: 10) {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 14)
                                    .aspectRatio(ProductPhoto.fallbackAspectRatio, contentMode: .fit)
                            }
                        }
                    }
                    .foregroundStyle(Theme.colors.surfaceRaised)
                    .feedCardBackground()
                }
            }
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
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
        .environment(tags)
        .preferredColorScheme(.dark)
}
