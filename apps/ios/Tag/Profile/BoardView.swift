import DesignTokens
import SwiftUI

/// Board: one of your boards. View mode shows its Tags in Compact, Default or Wide with Add Tags floating below;
/// the header switches who can see it, shares its link and enters edit mode, where Tags are dragged to reorder, ✕ takes
/// one off the board and the header can delete the board.
struct BoardView: View {
    @State private var model: BoardModel
    @Environment(TagStore.self) private var tags
    @Environment(\.dismiss) private var dismiss
    @State private var addingTags = false
    @State private var confirmingDelete = false
    @AppStorage("layout.board") private var layout: GridLayout = .default

    private let backend: any BoardsBackend
    private let boards: BoardsModel
    /// Told the board each time it changes, so Profile's board card stays current.
    private let changed: (BoardSummary) -> Void
    /// Opens the Explore tab, from the Add Tags picker.
    private let browseExplore: () -> Void

    /// - Parameters:
    ///   - board: The board as Profile last saw it.
    ///   - backend: The boards API.
    ///   - sharePrompt: Records the one-time "Share with friends?" prompt for the signed-in account.
    ///   - changed: Told the board each time it changes.
    ///   - boards: The viewer's boards, which own the board's visibility writer.
    ///   - changes: Told when Tags start and finish joining or leaving the board.
    ///   - browseExplore: Opens the Explore tab.
    init(
        board: BoardSummary,
        backend: any BoardsBackend,
        sharePrompt: SharePrompt,
        changed: @escaping (BoardSummary) -> Void,
        boards: BoardsModel,
        changes: TagBoardChanges,
        browseExplore: @escaping () -> Void
    ) {
        _model = State(initialValue: BoardModel(
            board: board, boards: boards, backend: backend, sharePrompt: sharePrompt, changes: changes
        ))
        self.backend = backend
        self.boards = boards
        self.changed = changed
        self.browseExplore = browseExplore
    }

    var body: some View {
        @Bindable var model = model
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            content
        }
        .safeAreaInset(edge: .bottom) { floatingButton }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.isEditing)
        .toolbarVisibility(.hidden, for: .tabBar)
        .toolbar { toolbar }
        .postingToasts(model.toast, to: tags)
        .task { await model.load() }
        .refreshable { await model.load() }
        .onChange(of: model.board) { _, board in changed(board) }
        .onChange(of: tags.revision) { Task { await model.load() } }
        .sheet(isPresented: $addingTags) {
            AddTagsView(board: model.board, backend: backend, browseExplore: browseExplore) { picked in
                Task { await model.add(picked) }
            }
        }
        .sheet(isPresented: $confirmingDelete, onDismiss: leaveIfDeleted) {
            DeleteBoardSheet(board: model.board, boards: boards)
        }
        .alert("Share with friends?", isPresented: $model.offersShare) {
            Button("Share with friends") { Task { await model.shareWithFriends() } }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Friends will see \(model.board.name) on your profile. You can make it private again anytime.")
        }
    }

    private func leaveIfDeleted() {
        if boards.wasDeleted(model.board.id) { dismiss() }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text(model.board.name)
                    .font(Theme.Typography.heading.font)
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(1)
                Text(model.headerSubtitle)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
        if model.isEditing {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Delete board", systemImage: "trash") { confirmingDelete = true }
                    .tint(Theme.colors.redText)
            }
        } else if model.phase != .gone {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Edit board", systemImage: "pencil") { model.isEditing = true }
                    .disabled(model.phase != .loaded)
                Button(model.board.visibility.toggleAccessibilityLabel, systemImage: model.board.visibility.symbolName) {
                    Task { await model.toggleVisibility() }
                }
            }
            if let link = BoardLink.url(boardID: model.board.id) {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: link, subject: Text(model.board.name)) {
                        Text("Share")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.colors.lavender)
                    .foregroundStyle(Theme.colors.ink)
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading where model.items.isEmpty:
            loadingGrid
        case .failed:
            ProfileMessage(title: "Couldn't load this board", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await model.load() }
            }
        case .gone:
            ProfileMessage(title: "This board is no longer available", message: "It may have been deleted.", actionTitle: nil, action: nil)
        default:
            if model.items.isEmpty {
                EmptyBoardCard { addingTags = true }
            } else {
                grid
            }
        }
    }

    private var grid: some View {
        ScrollView {
            HStack {
                Text(model.hint)
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(Theme.colors.muted)
                Spacer()
                LayoutPicker(selection: $layout)
            }
            .padding(.bottom, Theme.Spacing.space3)
            MasonryGrid(items: model.items, layout: layout, aspectRatio: { $0.product.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio }) { item in
                if model.isEditing {
                    EditableBoardCard(item: item, layout: layout, model: model)
                } else {
                    NavigationLink(value: item.product) {
                        SavedTagCardView(product: item.product, layout: layout, caption: item.product.priceAndStore)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, Theme.Spacing.space8)
        }
        .contentMargins(.horizontal, Theme.Spacing.space3, for: .scrollContent)
        .animation(.snappy, value: model.items)
    }

    private var loadingGrid: some View {
        ScrollView {
            MasonryGrid(items: PlaceholderCard.all, layout: layout, aspectRatio: \.aspectRatio) { _ in
                ProductPhoto(image: nil, cdnWidth: layout.cdnWidth)
                    .clipShape(.rect(cornerRadius: Theme.Radius.md))
            }
            .padding(.top, 46)
        }
        .contentMargins(.horizontal, Theme.Spacing.space3, for: .scrollContent)
        .scrollDisabled(true)
        .accessibilityLabel("Loading")
    }

    @ViewBuilder private var floatingButton: some View {
        if model.isEditing {
            FloatingCapsuleButton(title: "Done", systemImage: nil, fill: Theme.colors.text) {
                model.isEditing = false
            }
        } else if model.phase == .loaded, !model.items.isEmpty {
            FloatingCapsuleButton(title: "Add Tags", systemImage: "plus", fill: Theme.colors.lavender) {
                addingTags = true
            }
        }
    }
}

/// The confirm for deleting a board. It closes once the board is gone; a failed delete keeps the board and says so.
private struct DeleteBoardSheet: View {
    let board: BoardSummary
    let boards: BoardsModel

    @Environment(\.dismiss) private var dismiss
    @State private var deleting = false
    @State private var failed = false

    var body: some View {
        DestructiveConfirmSheet(
            title: "Delete \(board.name)?",
            message: board.tagCount == 0 ? "This can't be undone." : "Its Tags stay in your Tags. This can't be undone.",
            actionTitle: "Delete board",
            isWorking: deleting,
            error: failed ? "Couldn't delete the board — try again" : nil,
            confirm: delete
        )
    }

    private func delete() {
        deleting = true
        failed = false
        Task {
            if await boards.delete(board) {
                dismiss()
            } else {
                deleting = false
                failed = true
            }
        }
    }
}

/// A Tag in a board's edit mode: drag it onto another Tag to move it there, or ✕ to take it off the board.
private struct EditableBoardCard: View {
    let item: BoardItem
    let layout: GridLayout
    let model: BoardModel

    var body: some View {
        SavedTagCardView(product: item.product, layout: layout, caption: item.product.priceAndStore, showsPhotoChips: false)
            .overlay(alignment: .topLeading) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.colors.text)
                    .frame(width: 32, height: 32)
                    .background(Theme.colors.photoChip, in: .circle)
                    .padding(6)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    Task { await model.remove(item.id) }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.colors.text)
                        .frame(width: 32, height: 32)
                        .background(Theme.colors.photoChip, in: .circle)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(item.product.title) from this board")
            }
            .draggable(item.id) {
                ProductPhoto(image: item.product.image, cdnWidth: .compact)
                    .frame(width: 90)
                    .clipShape(.rect(cornerRadius: Theme.Radius.sm))
            }
            .dropDestination(for: String.self) { dropped, _ in
                guard let dragged = dropped.first else { return false }
                Task { await model.move(dragged, onto: item.id) }
                return true
            }
            .accessibilityActions {
                if let index = model.items.firstIndex(of: item) {
                    if index > 0 {
                        Button("Move earlier") { Task { await model.move(item.id, onto: model.items[index - 1].id) } }
                    }
                    if index < model.items.count - 1 {
                        Button("Move later") { Task { await model.move(item.id, onto: model.items[index + 1].id) } }
                    }
                }
            }
    }
}

/// An empty board: "An empty board", a hint, and Add Tags.
private struct EmptyBoardCard: View {
    let addTags: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack(alignment: .topLeading) {
                dashed.frame(width: 60, height: 78).rotationEffect(.degrees(-8)).offset(x: 6, y: 12)
                dashed.frame(width: 54, height: 70).rotationEffect(.degrees(6)).offset(x: 46)
                dashed.frame(width: 56, height: 74).rotationEffect(.degrees(-3)).offset(x: 80, y: 28)
            }
            .frame(width: 140, height: 110, alignment: .topLeading)
            .accessibilityHidden(true)
            Text("An empty board")
                .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Text("Add Tags you've saved. You can reorder them anytime.")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            Button(action: addTags) {
                Label("Add Tags", systemImage: "plus")
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space6)
                    .frame(height: 52)
                    .background(Theme.colors.lavender, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
        }
        .padding(Theme.Spacing.space8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.colors.surface, in: .rect(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).strokeBorder(Theme.colors.line))
        .padding(.horizontal, Theme.Spacing.space3)
        .padding(.vertical, Theme.Spacing.space3)
    }

    private var dashed: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Theme.colors.lineDashed, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
    }
}

/// A capsule button floating above the bottom edge, such as Add Tags or Done.
struct FloatingCapsuleButton: View {
    let title: String
    let systemImage: String?
    let fill: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.space2) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
            .foregroundStyle(Theme.colors.ink)
            .padding(.horizontal, Theme.Spacing.space8)
            .frame(height: 52)
            .background(fill, in: .capsule)
            .shadow(color: .black.opacity(0.45), radius: 15, y: 10)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .padding(.bottom, Theme.Spacing.space2)
    }
}

/// A centered title, message and optional button, for a screen's error or gone state.
struct ProfileMessage: View {
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.Spacing.space2) {
            Text(title)
                .font(Theme.Typography.heading.font)
                .foregroundStyle(Theme.colors.text)
            Text(message)
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .tint(Theme.colors.lavender)
                    .padding(.top, Theme.Spacing.space2)
            }
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A photo-sized placeholder shown while a grid loads.
struct PlaceholderCard: Identifiable {
    let id: Int
    let aspectRatio: CGFloat

    /// Enough placeholders to fill a screen, at mixed heights like real photos.
    static let all: [PlaceholderCard] = [0.8, 0.66, 1, 0.75, 0.8, 1.2, 0.7, 0.9, 0.8]
        .enumerated()
        .map { PlaceholderCard(id: $0.offset, aspectRatio: $0.element) }
}
