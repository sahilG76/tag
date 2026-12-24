import DesignTokens
import SwiftUI

/// The Add Tags picker: pick from your Tags to add to a board, or find new ones in Explore.
struct AddTagsView: View {
    let board: BoardSummary
    let browseExplore: () -> Void
    /// Told the picked Tags, in the order they were picked, when Add is tapped.
    let add: ([SavedTag]) -> Void

    @State private var model: AddTagsModel
    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - board: The board the picked Tags go on.
    ///   - backend: The boards API.
    ///   - browseExplore: Opens the Explore tab.
    ///   - add: Told the picked Tags when Add is tapped.
    init(board: BoardSummary, backend: any BoardsBackend, browseExplore: @escaping () -> Void, add: @escaping ([SavedTag]) -> Void) {
        self.board = board
        self.browseExplore = browseExplore
        self.add = add
        _model = State(initialValue: AddTagsModel(boardID: board.id, backend: backend))
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 3)

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                content
            }
            .safeAreaInset(edge: .top, spacing: 0) { searchField }
            .safeAreaInset(edge: .bottom, spacing: 0) { addBar }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Add to \(board.name)")
                            .font(.custom(Theme.Typography.family, size: 17).weight(.bold))
                            .foregroundStyle(Theme.colors.text)
                            .lineLimit(1)
                        Text("From your Tags")
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.muted)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .presentationBackground(Theme.colors.ground)
        .task { await model.load() }
    }

    private var searchField: some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.colors.muted)
                .accessibilityHidden(true)
            TextField("Search your Tags", text: $model.query)
                .font(.custom(Theme.Typography.family, size: 15))
                .foregroundStyle(Theme.colors.text)
                .tint(Theme.colors.lavender)
                .autocorrectionDisabled()
                .submitLabel(.search)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Theme.colors.surface, in: .capsule)
        .overlay(Capsule().strokeBorder(Theme.colors.line))
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space2)
        .background(Theme.colors.ground)
    }

    @ViewBuilder private var content: some View {
        switch model.tags.phase {
        case .loading:
            ProgressView().tint(Theme.colors.muted)
        case .failed:
            ProfileMessage(title: "Couldn't load your Tags", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await model.load() }
            }
        case .loaded:
            ScrollView {
                if model.candidates.isEmpty && model.failed {
                    retryRow
                } else if model.candidates.isEmpty && model.mayHaveMore {
                    ProgressView()
                        .tint(Theme.colors.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.space8)
                        .task(id: model.query) { await model.loadMoreCandidates() }
                } else if model.candidates.isEmpty {
                    Text(emptyMessage)
                        .font(Theme.Typography.body.font)
                        .foregroundStyle(Theme.colors.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.space8)
                } else {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(model.candidates) { tag in
                            PickableTag(tag: tag, selected: model.isSelected(tag.id)) { model.toggle(tag.id) }
                                .onAppear {
                                    if tag.id == model.candidates.last?.id { Task { await model.loadMoreCandidates() } }
                                }
                        }
                    }
                }
                if model.failed && !model.candidates.isEmpty {
                    retryRow
                }
                exploreLink
                    .padding(.top, Theme.Spacing.space4)
            }
            .contentMargins(Theme.Spacing.space4, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private var retryRow: some View {
        HStack(spacing: Theme.Spacing.space2) {
            Text("Couldn't load more Tags.")
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.redText)
            Button("Retry") { Task { await model.loadMoreCandidates() } }
                .font(Theme.Typography.label.font)
                .tint(Theme.colors.lavender)
        }
        .frame(maxWidth: .infinity, minHeight: 52)
    }

    private var emptyMessage: String {
        if !model.query.trimmingCharacters(in: .whitespaces).isEmpty { return "No Tags match \u{201C}\(model.query)\u{201D}" }
        return model.tags.tags.isEmpty ? "Nothing saved yet" : "Every Tag you've saved is on this board"
    }

    private var exploreLink: some View {
        Button {
            dismiss()
            browseExplore()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "safari")
                VStack(alignment: .leading, spacing: 0) {
                    Text("Missing something?")
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                    Text("Find new Tags in Explore")
                        .font(Theme.Typography.label.font)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.colors.muted)
            }
            .foregroundStyle(Theme.colors.text)
            .padding(.horizontal, Theme.Spacing.space4)
            .padding(.vertical, 14)
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.colors.lineDashed, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var addBar: some View {
        Button {
            add(model.selectedTags)
            dismiss()
        } label: {
            Text(model.addTitle)
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(model.selection.isEmpty ? Theme.colors.muted : Theme.colors.ink)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(model.selection.isEmpty ? Theme.colors.line : Theme.colors.lavender, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(model.selection.isEmpty)
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.top, Theme.Spacing.space3)
        .padding(.bottom, Theme.Spacing.space2)
        .background(Theme.colors.ground)
        .overlay(alignment: .top) { Divider().overlay(Theme.colors.line) }
    }
}

/// One Tag in the Add Tags picker: its photo with a check, then its store and title.
private struct PickableTag: View {
    let tag: SavedTag
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 0) {
                Theme.colors.surface
                    .frame(height: 130)
                    .overlay {
                        ProductPhoto(image: tag.product.image, cdnWidth: .compact)
                            .padding(selected ? 3 : 0)
                    }
                    .clipShape(.rect(cornerRadius: 16))
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.colors.text, lineWidth: 3)
                        }
                    }
                    .overlay(alignment: .topTrailing) { check.padding(Theme.Spacing.space2) }
                Text(tag.product.store)
                    .font(.custom(Theme.Typography.family, size: 11))
                    .foregroundStyle(Theme.colors.muted)
                    .padding(.top, 6)
                Text(tag.product.title)
                    .font(Theme.Typography.label.font)
                    .foregroundStyle(Theme.colors.text)
            }
            .lineLimit(1)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tag.product.title)
        .accessibilityValue(tag.product.store)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .sensoryFeedback(.selection, trigger: selected)
    }

    @ViewBuilder private var check: some View {
        if selected {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.colors.ink)
                .frame(width: 26, height: 26)
                .background(Theme.colors.text, in: .circle)
        } else {
            Circle()
                .fill(Theme.colors.photoChip)
                .strokeBorder(Theme.colors.text.opacity(0.7), lineWidth: 1.5)
                .frame(width: 26, height: 26)
        }
    }
}
