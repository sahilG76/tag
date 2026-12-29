import DesignTokens
import SwiftUI

/// The Profile tab's root: who you are, then your Boards and Tags behind centered Boards | Tags tabs, between search and
/// New board. With no boards yet, Boards is the empty profile. Search and New board show on both, unless nothing is saved
/// at all.
struct ProfileView: View {
    @Environment(APIStore.self) private var api
    @Environment(BoardsModel.self) private var boards

    /// Opens the Explore tab.
    let browseExplore: () -> Void

    var body: some View {
        ProfileScreen(backend: APIBoardsBackend(client: api.client), boards: boards, browseExplore: browseExplore)
            .id(api.environment.baseURL)
    }
}

/// Which of Profile's tabs is showing.
enum ProfileSection: String, CaseIterable, Identifiable {
    case boards
    case tags

    var id: Self { self }

    var title: String {
        self == .boards ? "Boards" : "Tags"
    }
}

/// Profile's screen over a given boards API: the header, Boards | Tags, and the boards and Tags screens they open.
struct ProfileScreen: View {
    private enum Route: Hashable {
        case search
    }

    let backend: any BoardsBackend
    let browseExplore: () -> Void

    @Environment(SessionModel.self) private var session
    @Environment(TagStore.self) private var tagStore
    @Environment(AccountStore.self) private var account
    @State private var tags: SavedTagsModel
    private let boards: BoardsModel
    @State private var path = NavigationPath()
    @State private var section: ProfileSection = .boards
    @State private var naming = false
    @State private var editingProfile = false
    @State private var reordering = false
    /// Whether the layout switch has scrolled off the page and floats beside Settings.
    @State private var switchFloats = false
    @AppStorage("layout.boards") private var boardsLayout: GridLayout = .default
    @AppStorage("layout.tags") private var tagsLayout: GridLayout = .default

    /// - Parameters:
    ///   - backend: The boards API.
    ///   - boards: The viewer's boards, shared with the save sheet.
    ///   - browseExplore: Opens the Explore tab.
    init(backend: any BoardsBackend, boards: BoardsModel, browseExplore: @escaping () -> Void) {
        self.backend = backend
        self.boards = boards
        self.browseExplore = browseExplore
        _tags = State(initialValue: SavedTagsModel(backend: backend))
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch section {
                case .boards: boardsSection
                case .tags: tagsSection
                }
            }
            .floatingControls(rowHeight: Self.headerHeight) {
                HStack(spacing: Theme.Spacing.space2) {
                    if switchFloats {
                        LayoutPicker(selection: section == .boards ? $boardsLayout : $tagsLayout)
                            .transition(.opacity)
                    }
                    settingsButton
                }
            }
            .onChange(of: section) { switchFloats = false }
            .background(Theme.colors.ground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: BoardSummary.self) { board in
                BoardView(
                    board: board,
                    backend: backend,
                    sharePrompt: SharePrompt(accountID: session.userID?.uuidString.lowercased()),
                    changed: boards.update,
                    boards: boards,
                    changes: TagBoardChanges(
                        willChange: tagStore.boardsWillChange(forProducts:),
                        didChange: tagStore.boardsDidChange(forProducts:)
                    ),
                    browseExplore: browseExplore
                )
            }
            .navigationDestination(for: ProductCard.self) { TagDetailView(product: $0) }
            .navigationDestination(for: Route.self) { _ in
                ProfileSearchView(backend: backend, layout: $tagsLayout, path: $path)
            }
            .sheet(isPresented: $naming) {
                NameBoardSheet { name in
                    guard let board = await boards.create(name: name) else { return false }
                    path.append(board)
                    return true
                }
            }
            .sheet(isPresented: $reordering) {
                ReorderBoardsSheet(model: boards)
            }
            .sheet(isPresented: $editingProfile) {
                EditProfileView(account: account) { saved in
                    editingProfile = false
                    if saved { tagStore.post(.success("Profile saved")) }
                }
            }
        }
        .task { await account.load() }
        .task { await boards.load() }
        .task { await tags.load() }
        .onChange(of: tagStore.revision) { Task { await tags.load() } }
        .onChange(of: path.count) { _, count in
            guard count == 0 else { return }
            Task {
                await boards.load()
                await tags.load()
            }
        }
    }

    // MARK: - Header

    private static let headerHeight: CGFloat = 56

    /// What scrolls above either section: who you are, search, the section tabs and New board.
    private var top: some View {
        VStack(spacing: 0) {
            header
            navigationRow
        }
        .padding(.horizontal, -Theme.Spacing.space4)
    }

    /// A section that doesn't scroll, below the same top.
    private func still(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            top.padding(.horizontal, Theme.Spacing.space4)
            content()
        }
    }

    private var header: some View {
        TitleRow(height: Self.headerHeight) {
            if let profile = account.profile {
                Button {
                    editingProfile = true
                } label: {
                    identity(profile).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edit profile")
            }
        } controls: {
            settingsButton
        }
        .padding(.leading, Theme.Spacing.space6)
        .padding(.trailing, Theme.Spacing.space4)
    }

    private var settingsButton: some View {
        NavigationLink {
            SettingsView()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 18))
                .foregroundStyle(Theme.colors.text)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
                .glassControl(in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
    }

    private func identity(_ profile: AccountProfile) -> some View {
        HStack(spacing: 14) {
            ProfileAvatar(name: profile.name, photoKey: profile.photoKey, size: 56)
                .overlay(alignment: .bottomTrailing) { EditBadge(size: 24).offset(x: 5, y: 5) }
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                    .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                Text(subtitle(profile))
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(Theme.colors.muted)
            }
        }
    }

    private func subtitle(_ profile: AccountProfile) -> String {
        let count = boards.boards.count == 1 ? "1 board" : "\(boards.boards.count) boards"
        guard let username = profile.username else { return count }
        return boards.phase == .loaded ? "@\(username) · \(count)" : "@\(username)"
    }

    private var navigationRow: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if !nothingSaved {
                NavigationLink(value: Route.search) { navigationIcon("magnifyingglass") }
                    .accessibilityLabel(ProfileSearchView.prompt)
            }
            sectionTabs.frame(maxWidth: .infinity)
            if !nothingSaved {
                Button { naming = true } label: { navigationIcon("plus") }
                    .accessibilityLabel("New board")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.top, 6)
    }

    private func navigationIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(Theme.colors.text)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
    }

    private var sectionTabs: some View {
        HStack(spacing: 32) {
            ForEach(ProfileSection.allCases) { tab in
                let selected = tab == section
                Button {
                    section = tab
                } label: {
                    Text(tab.title)
                        .font(.custom(Theme.Typography.family, size: 17).weight(selected ? .bold : .medium))
                        .foregroundStyle(selected ? Theme.colors.text : Theme.colors.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.bottom, 10)
                        .frame(minHeight: 44, alignment: .bottom)
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(Theme.colors.text).frame(height: 2) }
                        }
                        .contentShape(.rect)
                }
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .sensoryFeedback(.selection, trigger: section)
    }

    private var nothingSaved: Bool {
        boards.phase == .loaded && boards.boards.isEmpty && tags.phase == .loaded && tags.tags.isEmpty
    }

    // MARK: - Boards

    @ViewBuilder private var boardsSection: some View {
        switch boards.phase {
        case .loading:
            still { BoardsPlaceholderGrid(layout: boardsLayout, controlsHeight: 68) }
        case .failed:
            still {
                ProfileMessage(title: "Couldn't load your boards", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await boards.load() }
                }
            }
        case .loaded where boards.boards.isEmpty:
            still {
                ViewThatFits(in: .vertical) {
                    emptyProfile
                    ScrollView { emptyProfile }
                }
            }
        case .loaded:
            ScrollView {
                VStack(spacing: 0) {
                    top
                    boardsControls
                }
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: boardsLayout.columnSpacing, alignment: .top), count: boardsLayout.columns),
                    spacing: boardsLayout.rowSpacing
                ) {
                    ForEach(boards.boards) { board in
                        NavigationLink(value: board) {
                            BoardCardView(board: board, layout: boardsLayout) {
                                Task { await boards.toggleVisibility(of: board.id) }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens the board")
                    }
                }
                .padding(.bottom, 96)
            }
            .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
            .tagRefreshable { await boards.load() }
        }
    }

    private var emptyProfile: some View {
        EmptyProfileCard(startBoard: { naming = true }, browseExplore: browseExplore)
            .padding(.top, Theme.Spacing.space6)
            .padding(.bottom, 96)
    }

    private var boardsControls: some View {
        HStack(spacing: Theme.Spacing.space1) {
            Menu {
                Picker("Sort", selection: Binding(get: { boards.sort }, set: { value in Task { await boards.switchSort(to: value) } })) {
                    ForEach(BoardSort.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                HStack(spacing: Theme.Spacing.space1) {
                    Text(boards.sort.title)
                        .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(Theme.colors.text)
                .padding(.horizontal, Theme.Spacing.space3)
                .frame(height: 36)
                .background(Theme.colors.surfaceRaised, in: .capsule)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityLabel("Sort: \(boards.sort.title)")
            if boards.canReorder {
                Button { reordering = true } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.colors.text)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reorder boards")
            }
            Spacer()
            LayoutPicker(selection: $boardsLayout)
                .handsOver(to: $switchFloats, rowHeight: Self.headerHeight)
        }
        .frame(minHeight: 44)
        .padding(.top, Theme.Spacing.space3)
        .padding(.bottom, Theme.Spacing.space1)
    }

    // MARK: - Tags

    @ViewBuilder private var tagsSection: some View {
        switch tags.phase {
        case .loading:
            still {
                ScrollView {
                    MasonryGrid(items: PlaceholderCard.all, layout: tagsLayout, aspectRatio: \.aspectRatio) { _ in
                        ProductPhoto(image: nil, cdnWidth: tagsLayout.cdnWidth)
                            .clipShape(.rect(cornerRadius: Theme.Radius.md))
                    }
                    .padding(.top, 68)
                    .accessibilityElement()
                    .accessibilityLabel("Loading your Tags")
                }
                .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
                .scrollDisabled(true)
            }
        case .failed:
            still {
                ProfileMessage(title: "Couldn't load your Tags", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await tags.load() }
                }
            }
        case .loaded where tags.tags.isEmpty:
            still {
                ProfileMessage(title: "Nothing saved yet", message: "Tag products in Explore and they show up here.", actionTitle: "Browse Explore", action: browseExplore)
            }
        case .loaded:
            ScrollView {
                VStack(spacing: 0) {
                    top
                    HStack(spacing: Theme.Spacing.space2) {
                        Text(tagsHint)
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        LayoutPicker(selection: $tagsLayout)
                            .handsOver(to: $switchFloats, rowHeight: Self.headerHeight)
                    }
                    .frame(minHeight: 44)
                    .padding(.top, Theme.Spacing.space3)
                    .padding(.bottom, Theme.Spacing.space1)
                }
                MasonryGrid(items: tags.tags, layout: tagsLayout, aspectRatio: { $0.product.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio }) { tag in
                    NavigationLink(value: tag.product) {
                        SavedTagCardView(product: tag.product, layout: tagsLayout, caption: tag.whereLabel)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if tag.id == tags.tags.last?.id { Task { await tags.loadMore() } }
                    }
                }
                .padding(.bottom, 96)
            }
            .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
            .tagRefreshable { await tags.load() }
        }
    }

    private var tagsHint: String {
        let count = tags.hasMore ? "\(tags.tags.count)+ Tags" : (tags.tags.count == 1 ? "1 Tag" : "\(tags.tags.count) Tags")
        return "\(count) · only you see this list. Friends see your boards."
    }
}

/// Board cards' shapes on `surface-raised` while the boards load, placed where the cards will be.
struct BoardsPlaceholderGrid: View {
    let layout: GridLayout
    /// The height of the controls that will be above the cards.
    let controlsHeight: CGFloat

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: layout.columnSpacing, alignment: .top), count: layout.columns),
                spacing: layout.rowSpacing
            ) {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                        BoardCover(cover: [], layout: layout)
                            .frame(height: layout.coverHeight)
                            .clipShape(.rect(cornerRadius: layout == .compact ? Theme.Radius.md : 16))
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Theme.colors.surfaceRaised)
                            .frame(width: 90, height: 12)
                            .padding(.horizontal, 4)
                    }
                }
            }
            .padding(.top, controlsHeight)
            .accessibilityElement()
            .accessibilityLabel("Loading your boards")
        }
        .contentMargins(.horizontal, Theme.Spacing.space4, for: .scrollContent)
        .scrollDisabled(true)
    }
}

/// The empty profile's dashed card: a stack of blank boards, "This is your profile", Start a board and Browse Explore.
private struct EmptyProfileCard: View {
    let startBoard: () -> Void
    let browseExplore: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            stackedBoards
            Text("This is your profile")
                .font(.custom(Theme.Typography.family, size: 24).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Text("Make your first board. It starts private — share it with friends whenever you're ready.")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 270)
            Button(action: startBoard) {
                Label("Start a board", systemImage: "plus")
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space6)
                    .frame(height: 52)
                    .background(Theme.colors.lavender, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, Theme.Spacing.space2)
            Button(action: browseExplore) {
                Text("or browse Explore first")
                    .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .underline()
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(Theme.Spacing.space8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg)
                .strokeBorder(Theme.colors.lineDashed, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        )
        .padding(.horizontal, Theme.Spacing.space4)
    }

    private var stackedBoards: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.line)
                .frame(width: 70, height: 90).rotationEffect(.degrees(-8)).offset(x: 10, y: 14)
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.lineStrong)
                .frame(width: 64, height: 80).rotationEffect(.degrees(6)).offset(x: 56)
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.line)
                .frame(width: 66, height: 86).rotationEffect(.degrees(-3)).offset(x: 96, y: 34)
        }
        .frame(width: 170, height: 130, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

#Preview {
    let api = APIStore()
    let tags = TagStore.live(api: api, accountID: nil)
    ProfileView {}
        .environment(api)
        .environment(AccountStore(backend: APIAccountBackend(api: api)))
        .environment(SessionModel(backend: APISessionBackend(api: api)))
        .environment(tags)
        .environment(tags.boards)
        .environment(RecentlyViewed(accountID: nil))
        .preferredColorScheme(.dark)
}
