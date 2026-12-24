import DesignTokens
import SwiftUI

/// The save sheet: pick any boards (last used checked for a new Tag), + New board, or Skip to keep it in Tags only.
/// A product tagged already reopens it with its boards checked and Remove from my Tags at the bottom.
///
/// Board rows stay disabled until the checks are set, so a late load never overwrites a pick. Editing a Tag waits for
/// its current boards before Save, Skip or + New board can replace them.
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
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            if naming {
                nameStep
            } else {
                pickStep
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space3)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.colors.surface)
        .presentationDetents(naming ? [.height(300)] : [mode == .edit ? .fraction(0.6) : .medium, .large])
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

    // MARK: - Pick boards

    private var pickStep: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            header
            Text("Add to boards · pick any")
                .textCase(.uppercase)
                .font(Theme.Typography.overline.font)
                .tracking(0.72)
                .foregroundStyle(Theme.colors.muted)
                .padding(.top, Theme.Spacing.space1)
            ScrollView {
                VStack(spacing: Theme.Spacing.space2) {
                    if savedTagFailed {
                        loadError("Couldn't load this Tag's boards.") {
                            await loadSavedTag()
                            seed()
                        }
                    }
                    boardRows
                    newBoardButton
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            saveButton
            skipButton
            if mode == .edit {
                removeButton
            }
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.space3) {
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
                    .lineLimit(1)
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
        if picked.isEmpty || !ready {
            Text("Pick a board, or skip")
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.muted)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.line, in: .capsule)
                .accessibilityAddTraits(.isButton)
                .accessibilityRemoveTraits(.isStaticText)
        } else {
            Button {
                tags.save(to: picked)
            } label: {
                Text(picked.count == 1 ? "Save to \(picked[0].name)" : "Save to \(picked.count) boards")
                    .lineLimit(1)
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.colors.lavender, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
        }
    }

    private var skipButton: some View {
        Button {
            tags.save(to: [])
        } label: {
            Text("Skip — just save it (private, in your Tags)")
                .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                .foregroundStyle(Theme.colors.text)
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
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Name a new board

    private var nameStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Name your board")
                    .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Back") { naming = false }
                    .font(Theme.Typography.label.font)
                    .tint(Theme.colors.lavender)
            }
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
                .frame(height: 52)
                .background(Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.text, lineWidth: 1.5)
                }
            Text("Starts private. Switch it to friends whenever you're ready.")
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
            Button(action: createBoard) {
                Text("Create board")
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.colors.lavender, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .disabled(trimmedName.isEmpty)
            .opacity(trimmedName.isEmpty ? 0.5 : 1)
        }
        .onAppear { nameFocused = true }
    }

    private var trimmedName: String {
        boardName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func createBoard() {
        guard !trimmedName.isEmpty, trimmedName.utf16.count <= Self.boardNameLimit, ready else { return }
        tags.saveToNewBoard(named: trimmedName, with: pickedBoards)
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
        let initial: [String]? = switch mode {
        case .new: tags.lastUsedBoardIDs
        case .edit: tags.boardIDs(for: request.product.id)
        }
        guard let initial, case .loaded(let boards) = tags.boardsPhase else { return }
        let known = Set(boards.map(\.id))
        checked = Set(initial).intersection(known)
        seeded = true
    }
}

private struct BoardRow: View {
    let board: BoardSummary
    let isChecked: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Theme.Spacing.space3) {
                ProductPhoto(image: board.cover.first, cdnWidth: .compact)
                    .frame(width: 28, height: 28)
                    .clipShape(.rect(cornerRadius: Theme.Radius.sm))
                Text(board.name)
                    .font(.custom(Theme.Typography.family, size: 15).weight(.medium))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                checkbox
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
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
