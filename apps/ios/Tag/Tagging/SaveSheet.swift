import DesignTokens
import SwiftUI

/// The save sheet: pick any boards (none checked for a new Tag), + New board, or Skip to keep it in Tags only.
/// A product tagged already reopens it with its boards checked and Remove from my Tags at the bottom. It has no Skip:
/// saving with no board checked is how a Tag leaves all its boards.
///
/// + New board and Save stay on screen while the boards scroll. At the accessibility text sizes the rest of the sheet
/// scrolls with the boards.
///
/// Board rows stay disabled until the checks are set, so a late load never overwrites a pick. Editing a Tag waits for
/// its current boards before Save or + New board can replace them.
struct SaveSheet: View {
    /// The longest board name, in UTF-16 code units as the API counts it.
    static let boardNameLimit = 60

    let request: TagStore.SheetRequest

    @Environment(TagStore.self) private var tags
    @State private var checked: Set<String> = []
    @State private var seeded = false
    @State private var savedTagFailed = false
    @State private var naming = false
    @State private var boardName = ""
    @State private var boardVisibility = BoardVisibility.private
    @State private var topHeight: CGFloat = 0
    @State private var listHeight: CGFloat = 0
    @State private var bottomHeight: CGFloat = 0
    @State private var nameHeight: CGFloat = 0
    @State private var hasMoreBelow = false
    @FocusState private var nameFocused: Bool
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            if naming {
                nameStep
            } else {
                pickStep
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, Self.topPadding)
        .padding(.bottom, Self.bottomPadding)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.colors.surface)
        .presentationDetents(detents)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.colors.surface)
        .presentationCornerRadius(24)
        .task {
            seed()
            async let boards: Void = tags.loadBoards()
            if mode == .edit { await loadSavedTag() }
            await boards
            seed()
        }
        .onChange(of: tags.boardsVersion(for: request.product.id)) {
            guard mode == .edit else { return }
            seeded = false
            Task {
                seed()
                await loadSavedTag()
                seed()
            }
        }
    }

    /// The sheet's mode now: an edit sheet whose Tag turns out not to exist becomes a sheet for a new Tag.
    private var mode: TagStore.SheetRequest.Mode {
        guard let current = tags.sheet, current.product.id == request.product.id else { return request.mode }
        return current.mode
    }

    // MARK: - Height

    private static let topPadding = Theme.Spacing.space6
    private static let bottomPadding = Theme.Spacing.space3
    private static let minNameHeight: CGFloat = 300

    private var detents: Set<PresentationDetent> {
        if textSize.isAccessibilitySize { return [.large] }
        if naming { return [.height(max(Self.topPadding + nameHeight + Self.bottomPadding, Self.minNameHeight))] }
        let list = BoardListHeight.preferred(content: listHeight)
        let spacing = 2 * Theme.Spacing.space2
        return [.height(Self.topPadding + topHeight + list + bottomHeight + spacing + Self.bottomPadding), .large]
    }

    // MARK: - Pick boards

    @ViewBuilder private var pickStep: some View {
        if textSize.isAccessibilitySize {
            boardList {
                heading
                boards
                leaveButton
            }
        } else {
            heading
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { topHeight = $0 }
            boardList { boards }
        }
        VStack(spacing: Theme.Spacing.space2) {
            newBoardButton
            saveButton
            if !textSize.isAccessibilitySize { leaveButton }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { bottomHeight = $0 }
    }

    private func boardList(@ViewBuilder content: () -> some View) -> some View {
        let rows = VStack(alignment: .leading, spacing: Theme.Spacing.space2, content: content)
        return GeometryReader { proxy in
            ScrollView {
                rows
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { listHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY < geometry.contentSize.height - 1
            } action: { _, more in
                hasMoreBelow = more
            }
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, hasMoreBelow ? .clear : .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: textSize.isAccessibilitySize ? BoardListHeight.largeTextFade : BoardListHeight.fade)
                }
            }
            .frame(height: textSize.isAccessibilitySize
                ? proxy.size.height
                : BoardListHeight.visible(content: listHeight, available: proxy.size.height))
        }
    }

    @ViewBuilder private var heading: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            header
            Text("Add to boards · pick any")
                .textCase(.uppercase)
                .font(Theme.Typography.overline.font)
                .tracking(0.72)
                .foregroundStyle(Theme.colors.muted)
                .padding(.top, Theme.Spacing.space1)
        }
    }

    @ViewBuilder private var boards: some View {
        if savedTagFailed {
            loadError("Couldn't load this Tag's boards.") {
                await loadSavedTag()
                seed()
            }
        }
        boardRows
    }

    private var header: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space2))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.space3))
        return layout {
            ProductPhoto(image: request.product.image, cdnWidth: .compact)
                .frame(width: 52, height: 60)
                .clipShape(.rect(cornerRadius: Theme.Radius.md))
            VStack(alignment: .leading, spacing: 2) {
                Text("Tagged")
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(Theme.colors.muted)
                Text(request.product.title)
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var boardRows: some View {
        switch tags.boardsPhase {
        case .loading:
            ProgressView()
                .tint(Theme.colors.muted)
                .frame(maxWidth: .infinity, minHeight: 52)
        case .failed:
            loadError("Couldn't load your boards.") {
                await tags.loadBoards()
                seed()
            }
        case .loaded(let boards):
            ForEach(boards) { board in
                BoardRow(board: board, isChecked: checked.contains(board.id)) {
                    if checked.contains(board.id) { checked.remove(board.id) } else { checked.insert(board.id) }
                }
                .disabled(!seeded)
            }
        }
    }

    private func loadError(_ message: String, retry: @escaping @MainActor () async -> Void) -> some View {
        HStack(spacing: Theme.Spacing.space2) {
            Text(message)
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.redText)
            Button("Retry") { Task { await retry() } }
                .font(Theme.Typography.label.font)
                .tint(Theme.colors.lavender)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 52)
    }

    private var newBoardButton: some View {
        Button {
            boardName = ""
            boardVisibility = .private
            naming = true
        } label: {
            Label("New board", systemImage: "plus")
                .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.space1)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.5)
    }

    @ViewBuilder private var saveButton: some View {
        let picked = pickedBoards
        if ready, mode.canSave(to: picked) {
            Button {
                tags.save(to: picked)
            } label: {
                saveLabel(for: picked)
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space4)
                    .padding(.vertical, Theme.Spacing.space1)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.colors.lavender, in: saveShape)
                    .contentShape(saveShape)
            }
            .buttonStyle(.plain)
        } else {
            Text(mode.canSkip ? "Pick a board, or skip" : "Save")
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.space4)
                .padding(.vertical, Theme.Spacing.space1)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.line, in: saveShape)
                .accessibilityAddTraits(.isButton)
                .accessibilityRemoveTraits(.isStaticText)
        }
    }

    private var saveShape: RoundedRectangle { RoundedRectangle(cornerRadius: 26) }

    @ViewBuilder private func saveLabel(for picked: [BoardSummary]) -> some View {
        if picked.count == 1 {
            ViewThatFits(in: .horizontal) {
                Text("Save to \(picked[0].name)").lineLimit(1)
                Text("Save to 1 board").multilineTextAlignment(.center)
            }
        } else {
            Text(picked.isEmpty ? "Save to no boards" : "Save to \(picked.count) boards")
                .multilineTextAlignment(.center)
        }
    }

    @ViewBuilder private var leaveButton: some View {
        if mode.canSkip { skipButton } else { removeButton }
    }

    private var skipButton: some View {
        Button {
            tags.save(to: [])
        } label: {
            Text("Skip — just save it (private, in your Tags)")
                .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.5)
    }

    private var removeButton: some View {
        Button {
            tags.removeTag()
        } label: {
            Text("Remove from my Tags")
                .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                .foregroundStyle(Theme.colors.redText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Name a new board

    private var nameStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                nameHeading
                TextField("Board name", text: $boardName)
                    .onChange(of: boardName) { old, new in
                        if new.utf16.count > Self.boardNameLimit { boardName = old }
                    }
                    .font(.custom(Theme.Typography.family, size: 16))
                    .foregroundStyle(Theme.colors.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($nameFocused)
                    .submitLabel(.done)
                    .onSubmit(createBoard)
                    .padding(.horizontal, 14)
                    .padding(.vertical, Theme.Spacing.space1)
                    .frame(minHeight: 52)
                    .background(Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.text, lineWidth: 1.5)
                    }
                BoardVisibilityPicker(selection: $boardVisibility)
                Button(action: createBoard) {
                    Text("Create board")
                        .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                        .foregroundStyle(Theme.colors.ink)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, Theme.Spacing.space4)
                        .padding(.vertical, Theme.Spacing.space1)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Theme.colors.lavender, in: saveShape)
                        .contentShape(saveShape)
                }
                .buttonStyle(.plain)
                .disabled(trimmedName.isEmpty)
                .opacity(trimmedName.isEmpty ? 0.5 : 1)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { nameHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear { nameFocused = true }
    }

    @ViewBuilder private var nameHeading: some View {
        let title = Text("Name your board")
            .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
            .foregroundStyle(Theme.colors.text)
            .accessibilityAddTraits(.isHeader)
        let back = Button("Back") { naming = false }
            .font(Theme.Typography.label.font)
            .tint(Theme.colors.lavender)
        if textSize.isAccessibilitySize {
            back
            title
        } else {
            HStack {
                title
                Spacer()
                back
            }
        }
    }

    private var trimmedName: String {
        boardName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func createBoard() {
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= Self.boardNameLimit, ready else { return }
        tags.saveToNewBoard(named: trimmedName, visibility: boardVisibility, with: pickedBoards)
    }

    // MARK: - Checked boards

    /// Whether Save, Skip and + New board can run: always for a new Tag, and once the checks are set when editing one,
    /// never while Profile is still saving a change to this Tag's boards.
    private var ready: Bool {
        (mode == .new || seeded) && !tags.isBoardsChangePending(for: request.product.id)
    }

    private func loadSavedTag() async {
        savedTagFailed = false
        do {
            try await tags.loadSavedTag(productID: request.product.id)
        } catch {
            guard !Task.isCancelled else { return }
            savedTagFailed = true
        }
    }

    private var pickedBoards: [BoardSummary] {
        guard case .loaded(let boards) = tags.boardsPhase else { return [] }
        return boards.filter { checked.contains($0.id) }
    }

    private func seed() {
        guard !seeded else { return }
        guard let initial = tags.initiallyCheckedBoardIDs(for: request.product.id, mode: mode), case .loaded(let boards) = tags.boardsPhase else { return }
        let known = Set(boards.map(\.id))
        checked = Set(initial).intersection(known)
        seeded = true
    }
}

/// How tall the save sheet's list of boards is, so that a list with more to show always ends partway through a row.
enum BoardListHeight {
    /// The height of one board's row.
    static let row: CGFloat = 52
    /// The height of the fade over the end of a list with more below.
    static let fade: CGFloat = 12
    /// The same fade at the accessibility text sizes, where rows vary in height: tall enough to dim whichever is last.
    static let largeTextFade: CGFloat = 52
    /// The most boards the sheet shows whole before it is pulled up.
    static let wholeRows = 4

    private static let roundingSlack: CGFloat = 1
    private static let pitch = row + Theme.Spacing.space2

    /// The list height the sheet opens with: every board when they are few, else ``wholeRows`` and half of the next.
    ///
    /// - Parameter content: The height of the whole list.
    static func preferred(content: CGFloat) -> CGFloat {
        min(content, CGFloat(wholeRows) * pitch + row / 2)
    }

    /// The list height within the room there is: all of it when the list fits, else down to the middle of the last row
    /// that has room for its half.
    ///
    /// - Parameters:
    ///   - content: The height of the whole list.
    ///   - available: The room between the heading and the buttons.
    static func visible(content: CGFloat, available: CGFloat) -> CGFloat {
        guard content > available + roundingSlack, available >= row / 2 else { return available }
        return ((available + roundingSlack - row / 2) / pitch).rounded(.down) * pitch + row / 2
    }
}

private struct BoardRow: View {
    let board: BoardSummary
    let isChecked: Bool
    let toggle: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.Spacing.space3) {
                ProductPhoto(image: board.cover.first, cdnWidth: .compact)
                    .frame(width: 28, height: 28)
                    .clipShape(.rect(cornerRadius: Theme.Radius.sm))
                Text(board.name)
                    .font(.custom(Theme.Typography.family, size: 15).weight(.medium))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                checkbox
            }
            .padding(.horizontal, 14)
            .padding(.vertical, Theme.Spacing.space1)
            .frame(minHeight: BoardListHeight.row)
            .background(Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(board.name)
        .accessibilityValue(isChecked ? "Checked" : "Not checked")
        .accessibilityAddTraits(isChecked ? .isSelected : [])
    }

    @ViewBuilder private var checkbox: some View {
        if isChecked {
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .heavy))
                .foregroundStyle(Theme.colors.ink)
                .frame(width: 24, height: 24)
                .background(Theme.colors.text, in: .rect(cornerRadius: 7))
        } else {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Theme.colors.lineDashed, lineWidth: 1.5)
                .frame(width: 24, height: 24)
        }
    }
}
