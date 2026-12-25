import DesignTokens
import SwiftUI

/// A Friends feed card: who it is about, when, and up to 3 of their products, each with its Tag button.
///
/// A friend's card opens their profile. A shared-board card opens the board, and its photo the profile.
struct FeedCardView: View {
    let card: FeedCard

    var body: some View {
        VStack(spacing: Theme.Spacing.space3) {
            HStack(spacing: 10) {
                NavigationLink(value: FriendsRoute.profile(card.friend)) {
                    ProfileAvatar(name: card.friend.name, photoKey: card.friend.photoKey, size: 36)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel("\(card.friend.firstName)'s profile")
                .accessibilityHidden(card.sharedBoard == nil)
                NavigationLink(value: headerRoute) {
                    HStack(spacing: Theme.Spacing.space2) {
                        Text(card.title)
                            .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                            .foregroundStyle(Theme.colors.text)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(FeedCard.age(of: card.activityAt))
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.muted)
                        if card.unread {
                            Circle()
                                .fill(Theme.colors.oliveText)
                                .frame(width: 8, height: 8)
                                .accessibilityLabel("New")
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            HStack(alignment: .top, spacing: 10) {
                ForEach(card.items) { item in
                    NavigationLink(value: FriendsRoute.product(item.product, from: FriendContext(friend: card.friend, boardName: item.board.name))) {
                        FeedProductView(product: item.product)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(card.items.count..<max(card.items.count, 3), id: \.self) { _ in
                    Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                }
            }
        }
        .feedCardBackground()
    }

    private var headerRoute: FriendsRoute {
        card.sharedBoard.map { .board($0, owner: card.friend) } ?? .profile(card.friend)
    }
}

/// A product on a feed card: its photo with a small Tag button, and its title.
private struct FeedProductView: View {
    let product: ProductCard

    @Environment(TagStore.self) private var tags

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProductPhoto(image: product.image, cdnWidth: .compact)
                .overlay(alignment: .bottomTrailing) {
                    TagButton(product: product, size: .feed, source: .feed)
                        .padding(TagButton.Size.feed.inset)
                }
                .clipShape(.rect(cornerRadius: 14))
            Text(product.title)
                .font(.custom(Theme.Typography.family, size: 12).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(1)
                .padding(.horizontal, 2)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: tags.isTagged(product) ? "Change Tag" : "Tag this") {
            tags.tapTagButton(product, source: .feed)
        }
    }
}

extension View {
    /// The raised, outlined surface of a Friends feed card.
    func feedCardBackground() -> some View {
        padding(14)
            .background(Theme.colors.surface, in: .rect(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.colors.line) }
    }
}
