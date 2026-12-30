import DesignTokens
import SwiftUI

/// Board: one of your boards. View mode shows its Tags in Compact, Default or Wide with Add Tags floating below;
/// the header switches who can see it, shares its link and enters edit mode, where Tags are dragged to reorder, ✕ takes
/// one off the board and the header renames or deletes the board.
struct BoardView: View {
    @State private var model: BoardModel
    @Environment(TagStore.self) private var tags
    @Environment(\.dismiss) private var dismiss
    @State private var addingTags = false
    @State private var confirmingDelete = false
    @FocusState private var naming: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    /// Whether the layout switch has scrolled off the page and floats in the navigation bar.
    @State private var switchFloats = false
    @AppStorage("layout.board") private var layout: GridLayout = .default
    @State private var drag = TagDrag()
    @State private var scroll = ScrollPosition()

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
        .edgeToEdgePage(hasTabBar: false)
        .measuresToastFloor()
        .safeAreaBar(edge: .bottom) { floatingButton }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.isEditing)
        .toolbar { toolbar }
        .postingToasts(model.toast, to: tags)
        .task { await model.load() }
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
        if model.isEditing {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Delete board", systemImage: "trash") {
                    naming = false
                    confirmingDelete = true
                }
                    .tint(Theme.colors.redText)
            }
        } else if model.phase != .gone {
            if switchFloats {
                ToolbarItem(placement: .topBarTrailing) { LayoutPicker(selection: $layout) }
                    .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit board", systemImage: "pencil") { model.startEditing() }
                    .disabled(model.phase != .loaded)
            }
        }
    }

    /// The board's name and who sees it, with the ways to change that, scrolling with the page.
    private var title: some View {
        let isLargeText = textSize.isAccessibilitySize
        let row = isLargeText
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space2))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.space2))
        return row {
            if model.isEditing {
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    nameField
                    subtitle
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.board.name)
                        .font(Self.nameFont)
                        .foregroundStyle(Theme.colors.text)
                        .lineLimit(isLargeText ? nil : 2)
                    subtitle
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !model.isEditing, model.phase != .gone {
                HStack(spacing: Theme.Spacing.space2) { sharing }
            }
        }
        .padding(.leading, Theme.Spacing.space1)
        .padding(.bottom, Theme.Spacing.space3)
    }

    private static let nameFont = Font.custom(Theme.Typography.family, size: 28).weight(.bold)

    private var subtitle: some View {
        Text(model.headerSubtitle)
            .font(Theme.Typography.caption.font)
            .foregroundStyle(Theme.colors.muted)
    }

    /// The board's name in edit mode, changed in place. It saves on Return and when typing ends elsewhere.
    private var nameField: some View {
        TextField("Board name", text: Binding(get: { model.nameDraft ?? model.board.name }, set: { model.typeName($0) }), axis: .vertical)
            .font(Self.nameFont)
            .foregroundStyle(Theme.colors.text)
            .tint(Theme.colors.lavender)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($naming)
            .submitLabel(.done)
            .onChange(of: model.nameDraft) { previous, _ in
                if model.fitName(after: previous) { naming = false }
            }
            .onChange(of: naming) { _, typing in
                if !typing { Task { await model.saveName() } }
            }
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.vertical, Theme.Spacing.space1)
            .frame(minHeight: 52)
            .background(Theme.colors.surface, in: .rect(cornerRadius: Theme.Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .strokeBorder(naming ? Theme.colors.text : Theme.colors.lineStrong, lineWidth: 1.5)
            }
            .contentShape(.rect)
            .onTapGesture { naming = true }
            .accessibilityLabel("Board name")
    }

    @ViewBuilder private var sharing: some View {
        Button {
            Task { await model.toggleVisibility() }
        } label: {
            Image(systemName: model.board.visibility.symbolName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.colors.text)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
                .glassControl(in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.board.visibility.toggleAccessibilityLabel)
        if let link = BoardLink.url(boardID: model.board.id) {
            ShareLink(item: link, subject: Text(model.board.name)) {
                Text("Share")
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.colors.lavender)
            .foregroundStyle(Theme.colors.ink)
        }
    }

    /// A state that doesn't scroll, below the board's title.
    private func still(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            title.padding(.horizontal, Theme.Spacing.space3)
            content()
                .frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading where model.items.isEmpty:
            still { loadingGrid }
        case .failed:
            still {
                ProfileMessage(title: "Couldn't load this board", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await model.load() }
                }
            }
        case .gone:
            ProfileMessage(title: "This board is no longer available", message: "It may have been deleted.", actionTitle: nil, action: nil)
        default:
            if model.items.isEmpty {
                emptyBoard
            } else {
                grid
            }
        }
    }

    /// The board's title over the empty board's card, which fills the page and scrolls when the keyboard leaves it no room.
    private var emptyBoard: some View {
        GeometryReader { page in
            ScrollView {
                VStack(spacing: 0) {
                    title.padding(.horizontal, Theme.Spacing.space3)
                    EmptyBoardCard { addingTags = true }
                }
                .frame(minHeight: page.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var grid: some View {
        ScrollView {
            title.padding(.horizontal, Theme.Spacing.space3)
            HStack {
                Text(model.hint)
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(Theme.colors.muted)
                Spacer()
                LayoutPicker(selection: $layout)
                    .handsOver(to: $switchFloats)
            }
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.bottom, Theme.Spacing.space3)
            if model.isEditing {
                EditableBoardGrid(model: model, layout: layout, drag: drag)
                    .padding(.bottom, Theme.Spacing.space8)
            } else {
                MasonryGrid(items: model.items, layout: layout, aspectRatio: \.photoAspectRatio) { item in
                    NavigationLink(value: item.product) {
                        SavedTagCardView(product: item.product, layout: layout, caption: item.product.priceAndStore)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, Theme.Spacing.space8)
            }
        }
        .modifier(EdgeScrolling(drag: drag, position: $scroll))
        .scrollDismissesKeyboard(.immediately)
        .tagRefreshable { await model.load(quietly: false) }
        .animation(.snappy, value: model.items)
    }

    private var loadingGrid: some View {
        ScrollView {
            MasonryGrid(items: PlaceholderCard.all, layout: layout, aspectRatio: \.aspectRatio) { _ in
                ProductPhoto(image: nil, cdnWidth: layout.cdnWidth)
                    .clipShape(.rect(cornerRadius: PhotoGrid.cardRadius))
            }
            .padding(.top, 46)
        }
        .scrollDisabled(true)
        .accessibilityLabel("Loading")
    }

    @ViewBuilder private var floatingButton: some View {
        if model.isEditing {
            FloatingCapsuleButton(title: "Done", systemImage: nil, fill: Theme.colors.text) {
                Task { await model.finishEditing() }
            }
            .disabled(!model.canFinishEditing)
            .opacity(model.canFinishEditing ? 1 : 0.5)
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

/// A board's Tags in edit mode: press a Tag's handle and drag, and the others move out of the way.
private struct EditableBoardGrid: View {
    private static let space = "board-grid"

    let model: BoardModel
    let layout: GridLayout
    let drag: TagDrag

    @Namespace private var cards

    var body: some View {
        MasonryGrid(items: model.items, layout: layout, aspectRatio: \.photoAspectRatio) { item in
            EditableBoardCard(item: item, layout: layout, model: model)
                .opacity(drag.heldID == item.id ? 0 : 1)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { drag.setFrame($0, of: item.id) }
                .matchedGeometryEffect(id: item.id, in: cards)
                .transition(.identity)
        }
        .overlay(alignment: .topLeading) { HeldTag(model: model, layout: layout, drag: drag) }
        .coordinateSpace(.named(Self.space))
        .background { GridOriginReader(drag: drag).accessibilityHidden(true) }
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { _ in
            drag.gridMoved()
            takePlace()
        }
        .gesture(TagHandleGesture(
            isHandle: { drag.heldID == nil && drag.handle(at: $0) != nil },
            began: pickUp,
            moved: { point in
                drag.move(to: point)
                takePlace()
            },
            ended: letGo
        ))
        .onChange(of: model.items.map(\.id)) { old, new in
            for id in Set(old).subtracting(new) { drag.setFrame(nil, of: id) }
        }
        .onDisappear { letGo(dropped: false) }
        .sensoryFeedback(.selection, trigger: drag.heldID) { _, held in held != nil }
    }

    private func pickUp(at point: CGPoint) {
        guard let id = drag.handle(at: point), model.pickUp(id) else { return }
        drag.pickUp(id, at: point)
    }

    private func takePlace() {
        guard let target = drag.target(lastID: model.items.last?.id) else { return }
        model.drag(onto: target)
    }

    private func letGo(dropped: Bool) {
        guard drag.heldID != nil else { return }
        Task { await dropped ? model.drop() : model.cancelDrag() }
        withAnimation(.snappy(duration: 0.2)) { drag.settle() } completion: { drag.release() }
    }
}

/// The Tag being dragged, lifted above the others and under the finger.
private struct HeldTag: View {
    let model: BoardModel
    let layout: GridLayout
    let drag: TagDrag

    var body: some View {
        if let item = model.items.first(where: { $0.id == drag.heldID }) {
            SavedTagCardView(product: item.product, layout: layout, caption: item.product.priceAndStore, showsPhotoChips: false)
                .frame(width: drag.size.width)
                .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
                .scaleEffect(drag.scale, anchor: drag.anchor)
                .position(drag.center)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Scrolls a board while a held Tag is near its top or bottom edge.
private struct EdgeScrolling: ViewModifier {
    private struct Extent: Equatable {
        var offset: CGFloat = 0
        var range: ClosedRange<CGFloat> = 0...0
    }

    let drag: TagDrag
    @Binding var position: ScrollPosition

    @State private var extent = Extent()

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: Extent.self) { geometry in
                let top = -geometry.contentInsets.top
                let bottom = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height
                return Extent(offset: geometry.contentOffset.y, range: top...max(top, bottom))
            } action: { extent = $1 }
            .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                let frame = proxy.frame(in: .global)
                return frame.minY...max(frame.minY, frame.maxY)
            } action: { drag.viewport = $0 }
            .task(id: drag.scrollSpeed != 0) {
                var offset = extent.offset
                while drag.scrollSpeed != 0, !Task.isCancelled {
                    offset = min(max(offset + drag.scrollSpeed, extent.range.lowerBound), extent.range.upperBound)
                    position.scrollTo(y: offset)
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
    }
}

/// A Tag in a board's edit mode, with its drag handle and ✕ to take it off the board.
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

private extension BoardItem {
    var photoAspectRatio: CGFloat {
        product.image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio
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
