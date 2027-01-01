import APIClient
import DesignTokens
import SwiftUI

/// Tag detail: the product's photos with its Tag button, price, department, fit note and View at [store],
/// which is left out when the store may not be linked.
///
/// It opens with the card's photo, title and price, and fills in the rest once the product loads. The olive style label
/// shows only while the product is tagged, and the product reloads once a new Tag is saved, to fetch it. Opening it puts
/// the product first in ``RecentlyViewed``, again with its fresh details once they load.
struct TagDetailView: View {
    let product: ProductCard
    /// The friend's board it was opened from, or `nil` outside the Friends tab.
    var context: FriendContext?

    @Environment(APIStore.self) private var api
    @Environment(TagStore.self) private var tags
    @Environment(RecentlyViewed.self) private var recentlyViewed
    @Environment(\.dismiss) private var dismiss
    @State private var model = TagDetailModel()
    @State private var storePage: StorePage?

    private static let summarySpacing: CGFloat = 6
    private static let quickActionsSize: CGFloat = 44
    private static let storeRowOutset = (quickActionsSize - Theme.Typography.overline.lineHeight) / 2
    private static let factsTopPadding = 6 + Theme.Spacing.space2

    var body: some View {
        GeometryReader { screen in
            ScrollView {
                TagDetailLayout(
                    visibleHeight: screen.size.height + screen.safeAreaInsets.top,
                    photoAspectRatio: images.first?.aspectRatio ?? ProductPhoto.fallbackAspectRatio,
                    firstFactsRowHeight: Self.factsTopPadding + DetailChip.height + Theme.Spacing.space2
                ) {
                    photos
                        .overlay(alignment: .bottomTrailing) {
                            TagButton(product: card, size: .regular, source: .detail)
                                .padding(Theme.Spacing.space4)
                        }
                        .overlay(alignment: .bottomLeading) {
                            if let context { FriendContextChip(context: context) }
                        }
                    summary
                        .padding(.horizontal, Theme.Spacing.space6)
                        .padding(.top, Theme.Spacing.space6 - Self.storeRowOutset)
                    facts
                        .padding(.horizontal, Theme.Spacing.space6)
                        .padding(.top, Self.factsTopPadding)
                        .padding(.bottom, Theme.Spacing.space8)
                }
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .ignoresSafeArea(edges: .top)
            .statusBarFade()
        }
        .background(Theme.colors.ground)
        .measuresToastFloor()
        .safeAreaBar(edge: .bottom) {
            if detail?.hasStoreLink != false { viewAtStore }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            recentlyViewed.add(card)
            await load()
        }
        .onChange(of: detail?.card) { _, card in
            if let card { recentlyViewed.add(card) }
        }
        .onChange(of: tags.savedTagID(for: product.id)) { _, tagID in
            if tagID != nil { Task { await load() } }
        }
        .fullScreenCover(item: $storePage) { SafariView(url: $0.url).ignoresSafeArea() }
    }

    private var detail: ProductDetail? {
        if case .loaded(let detail) = model.phase { detail } else { nil }
    }

    private var card: ProductCard { detail?.card ?? product }

    private var images: [ProductImage] { detail?.photos ?? product.image.map { [$0] } ?? [] }

    @ViewBuilder private var photos: some View {
        if images.count > 1 {
            TabView {
                ForEach(images, id: \.key) { image in
                    ExtendedProductPhoto(image: image, cdnWidth: .detail)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .background(Theme.colors.surfaceRaised)
        } else {
            ExtendedProductPhoto(image: images.first, cdnWidth: .detail)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: Self.summarySpacing) {
            HStack(spacing: Theme.Spacing.space2) {
                Text(card.store.uppercased())
                    .font(Theme.Typography.overline.font)
                    .tracking(0.72)
                    .foregroundStyle(Theme.colors.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !tags.isTagged(card) {
                    QuickActionsButton(product: card, color: Theme.colors.text) { dismiss() }
                        .background(Theme.colors.surface, in: .circle)
                        .padding(.trailing, -Theme.Spacing.space2)
                }
            }
            .frame(minHeight: Self.quickActionsSize)
            .padding(.bottom, -Self.summarySpacing)
            Text(card.title)
                .font(Theme.Typography.title.font)
                .foregroundStyle(Theme.colors.text)
            if let price = card.price {
                Text(price)
                    .font(.custom(Theme.Typography.family, size: Theme.Typography.heading.size).weight(.medium))
                    .foregroundStyle(Theme.colors.text)
            }
        }
    }

    @ViewBuilder private var facts: some View {
        switch model.phase {
        case .loading:
            ProgressView()
                .tint(Theme.colors.muted)
        case .failed:
            HStack(spacing: Theme.Spacing.space2) {
                Text("Couldn't load the details.")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
                Button("Retry") { Task { await load() } }
                    .font(Theme.Typography.label.font)
                    .tint(Theme.colors.lavender)
            }
        case .loaded(let detail):
            FlowLayout(spacing: Theme.Spacing.space2) {
                if !detail.card.available {
                    DetailChip(text: "No longer available", style: .unavailable)
                }
                if let styleLabel = detail.styleLabel, tags.isTagged(card) {
                    DetailChip(text: styleLabel, style: .styleLabel)
                }
                ForEach(detail.departments, id: \.self) { DetailChip(text: $0, style: .department) }
                if let fitNote = detail.fitNote {
                    DetailChip(text: "Fit: \(fitNote)", style: .note)
                }
            }
        }
    }

    private var viewAtStore: some View {
        Button {
            if let url = detail?.outURL(apiBase: api.environment.baseURL) { storePage = StorePage(url: url) }
        } label: {
            HStack(spacing: Theme.Spacing.space2) {
                Text("View at \(card.store)")
                Image(systemName: "arrow.up.right")
            }
            .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Theme.colors.ground, in: .capsule)
            .overlay { Capsule().strokeBorder(Theme.colors.text, lineWidth: 1.5) }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(detail == nil)
        .opacity(detail == nil ? 0.5 : 1)
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space2)
    }

    private func load() async {
        let client = api.client
        let id = product.id
        await model.load {
            try await ProductDetail(client.getProduct(path: .init(id: id)).ok.body.json)
        }
    }
}

/// "From Maya's “Weekend market”" with the friend's photo, over the product's photo.
private struct FriendContextChip: View {
    let context: FriendContext

    var body: some View {
        HStack(spacing: Theme.Spacing.space2) {
            ProfileAvatar(name: context.friend.name, photoKey: context.friend.photoKey, size: 24)
            Text(context.label)
                .font(.custom(Theme.Typography.family, size: 12).weight(.medium))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(1)
        }
        .padding(.leading, 4)
        .padding(.trailing, Theme.Spacing.space3)
        .frame(height: 32)
        .background(Theme.colors.surface, in: .capsule)
        .padding(.leading, Theme.Spacing.space4)
        .padding(.trailing, 66)
        .padding(.bottom, Theme.Spacing.space4)
        .accessibilityElement(children: .combine)
    }
}

private struct StorePage: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct DetailChip: View {
    enum Style {
        case styleLabel
        case department
        case note
        case unavailable
    }

    static let height: CGFloat = 28

    let text: String
    let style: Style

    var body: some View {
        Text(text)
            .font(style == .note ? Theme.Typography.caption.font : Theme.Typography.overline.font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: Self.height)
            .background(background, in: .capsule)
            .overlay {
                if style == .department || style == .note {
                    Capsule().strokeBorder(Theme.colors.line, lineWidth: 1)
                }
            }
    }

    private var foreground: Color {
        switch style {
        case .styleLabel: Theme.colors.onOlive
        case .department: Theme.colors.text
        case .note: Theme.colors.muted
        case .unavailable: Theme.colors.onRed
        }
    }

    private var background: Color {
        switch style {
        case .styleLabel: Theme.colors.olive
        case .department, .note: Theme.colors.surface
        case .unavailable: Theme.colors.red
        }
    }
}
