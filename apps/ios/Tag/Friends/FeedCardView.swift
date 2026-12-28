import DesignTokens
import SwiftUI

/// A Friends feed card: who it is about, when, and a row of up to 5 of their products to swipe through, each with its
/// Tag button.
///
/// A friend's card opens their profile. A shared-board card opens the board, and its photo the profile.
struct FeedCardView: View {
    let card: FeedCard

    var body: some View {
        VStack(spacing: 10) {
            header
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(card.items) { item in
                        NavigationLink(value: FriendsRoute.product(item.product, from: FriendContext(friend: card.friend, board: item.board))) {
                            FeedProductView(product: item.product)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .contentMargins(.horizontal, FeedLayout.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private var header: some View {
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
                    Text(card.styledTitle)
                        .font(.custom(Theme.Typography.family, size: 14))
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
        .padding(.horizontal, FeedLayout.margin)
    }

    private var headerRoute: FriendsRoute {
        card.sharedBoard.map { .board($0, owner: card.friend) } ?? .profile(card.friend)
    }
}

/// The Friends feed's measurements, shared by its cards and their placeholder.
enum FeedLayout {
    /// The gap between the screen's edges and the feed. Rows of products scroll through it.
    static let margin: CGFloat = 20
    static let cardSpacing: CGFloat = 24
    static let photoSize = CGSize(width: 160, height: 200)
    static let photoRadius: CGFloat = 14
}

/// A product on a feed card: its photo, cropped to the row's height, with a small Tag button, then its title and price.
private struct FeedProductView: View {
    let product: ProductCard

    @Environment(TagStore.self) private var tags

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            CoverPhoto(image: product.image, cdnWidth: .default)
                .frame(width: FeedLayout.photoSize.width, height: FeedLayout.photoSize.height)
                .overlay(alignment: .bottomTrailing) {
                    TagButton(product: product, size: .feed, source: .feed)
                        .padding(TagButton.Size.feed.inset)
                }
                .clipShape(.rect(cornerRadius: FeedLayout.photoRadius))
                .padding(.bottom, 6)
            Group {
                Text(product.title)
                    .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                if let price = product.price {
                    Text(price)
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .frame(width: FeedLayout.photoSize.width)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: tags.isTagged(product) ? "Change Tag" : "Tag this") {
            tags.tapTagButton(product, source: .feed)
        }
    }
}
