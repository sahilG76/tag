import DesignTokens
import SwiftUI

/// Profile search: one search across your boards and Tags, from either Profile tab. Recently viewed products show before
/// typing, and below the results.
struct ProfileSearchView: View {
    /// The search bar's placeholder, on Profile and here.
    static let prompt = "Search your boards and Tags"

    @Environment(\.dismiss) private var dismiss
    @Environment(BoardsModel.self) private var boards
    @Environment(RecentlyViewed.self) private var recentlyViewed
    @Environment(TagStore.self) private var tags
    @State private var model: ProfileSearchModel
    @State private var opened = false
    @FocusState private var typing: Bool
    @Binding private var layout: GridLayout

    /// - Parameters:
    ///   - backend: The boards API.
    ///   - layout: The layout of Tags, shared with Profile's Tags tab.
    init(backend: any BoardsBackend, layout: Binding<GridLayout>) {
        _model = State(initialValue: ProfileSearchModel(backend: backend))
        _layout = layout
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: Theme.Spacing.space3) {
                    SearchBar(prompt: Self.prompt, text: $model.text, typing: $typing) { Task { await model.submit() } }
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.plain)
                        .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                        .foregroundStyle(Theme.colors.text)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .padding(.horizontal, Theme.Spacing.space4)
                .padding(.top, Theme.Spacing.space2)
                content
            }
        }
        .swipeBackWithHiddenBar()
        .onAppear {
            guard opened else {
                opened = true
                typing = true
                return
            }
            if model.phase != .start { Task { await model.refresh() } }
        }
        .onDisappear { typing = false }
        .onChange(of: tags.revision) { Task { await model.refresh() } }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .start:
            list { recents }
        case .loading:
            ProductGridPlaceholder(layout: layout)
                .padding(.top, Theme.Spacing.space8)
                .accessibilityLabel("Searching")
        case .failed:
            ProfileMessage(title: "Couldn't search", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await model.submit() }
            }
        case .loaded:
            list {
                if model.results.tags.isEmpty && foundBoards.isEmpty {
                    Text("Nothing in your boards or Tags for “\(model.query)”")
                        .font(Theme.Typography.body.font)
                        .foregroundStyle(Theme.colors.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                }
                if !model.results.tags.isEmpty { matchingTags }
                if !foundBoards.isEmpty { matchingBoards }
                recents
            }
        }
    }

    private func list(@ViewBuilder _ sections: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0, content: sections)
                .padding(.bottom, 96)
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .accessibilityAddTraits(.isHeader)
            .padding(.leading, 4)
            .padding(.top, 22)
            .padding(.bottom, 10)
    }

    // MARK: - Your Tags

    @ViewBuilder private var matchingTags: some View {
        HStack {
            sectionTitle("Your Tags")
            Spacer()
            LayoutPicker(selection: $layout)
                .padding(.top, 12)
        }
        MasonryGrid(
            items: model.results.tags,
            layout: layout,
            aspectRatio: { $0.product.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio }
        ) { tag in
            NavigationLink(value: tag.product) {
                SavedTagCardView(product: tag.product, layout: layout, caption: tag.whereLabel)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Your boards

    /// The boards found, as they are now, without any deleted since.
    private var foundBoards: [BoardSummary] {
        let current = Dictionary(boards.boards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return model.results.boards.filter { !boards.wasDeleted($0.id) }.map { current[$0.id] ?? $0 }
    }

    @ViewBuilder private var matchingBoards: some View {
        sectionTitle("Your boards")
        LazyVStack(spacing: Theme.Spacing.space3) {
            ForEach(foundBoards) { board in
                NavigationLink(value: board) { BoardRow(board: board) }
                    .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Recently viewed

    @ViewBuilder private var recents: some View {
        if !recentlyViewed.products.isEmpty {
            sectionTitle("Recently viewed")
            ScrollView(.horizontal) {
                LazyHStack(spacing: Theme.Spacing.space2) {
                    ForEach(recentlyViewed.products) { product in
                        NavigationLink(value: product) {
                            Color.clear
                                .overlay { ProductPhoto(image: product.image, cdnWidth: .compact) }
                                .containerRelativeFrame(.horizontal, count: 4, spacing: Theme.Spacing.space2)
                                .frame(height: 120)
                                .background(Theme.colors.surfaceRaised)
                                .clipShape(.rect(cornerRadius: Theme.Radius.md))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(product.title)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(height: 120)
        }
    }
}

/// A board in the results: a small square cover, its name and "7 Tags · Friends".
private struct BoardRow: View {
    let board: BoardSummary

    var body: some View {
        HStack(spacing: 14) {
            BoardCover(cover: Array(board.cover.prefix(1)), layout: .compact)
                .frame(width: 56, height: 56)
                .clipShape(.rect(cornerRadius: Theme.Radius.md))
            VStack(alignment: .leading, spacing: 0) {
                Text(board.name)
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                Text(board.cardCaption)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
