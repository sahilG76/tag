import DesignTokens
import SwiftUI

/// Explore's search: recent and suggested searches first, then results with their filter chips.
struct SearchView: View {
    private let backend: any SearchBackend

    @Environment(\.dismiss) private var dismiss
    @State private var model: SearchModel
    @State private var draft = SearchFilters()
    @State private var filtering = false
    @FocusState private var typing: Bool

    @AppStorage(GridLayout.exploreKey) private var layout: GridLayout = .default

    /// - Parameters:
    ///   - backend: The search API.
    ///   - accountID: The signed-in account, whose recent searches show.
    init(backend: any SearchBackend, accountID: String?) {
        self.backend = backend
        _model = State(initialValue: SearchModel(backend: backend, recents: RecentSearches(accountID: accountID)))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: Theme.Spacing.space2) {
                    backButton
                    SearchBar(text: $model.text, typing: $typing) { Task { await model.submit() } }
                }
                .padding(.leading, Theme.Spacing.space2)
                .padding(.trailing, Theme.Spacing.space4)
                .padding(.top, Theme.Spacing.space2)
                if model.phase == .start {
                    startList
                } else {
                    chips
                    results
                }
            }
        }
        .swipeBackWithHiddenBar()
        .sheet(isPresented: $filtering, onDismiss: { Task { await model.apply(draft) } }) {
            FiltersSheet(
                filters: $draft,
                count: FilterCount(
                    query: model.query,
                    known: model.phase == .loaded ? (model.filters.narrowing, model.total) : nil,
                    backend: backend
                )
            )
        }
        .task { await model.loadSuggestions() }
        .onAppear {
            if model.phase == .start { typing = true }
        }
    }

    private var backButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(Theme.colors.text)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back to Explore")
    }

    // MARK: - Before searching

    private var startList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !model.recents.queries.isEmpty {
                    HStack {
                        listTitle("Recent")
                        Spacer()
                        Button("Clear", action: model.recents.clear)
                            .buttonStyle(.plain)
                            .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
                            .foregroundStyle(Theme.colors.text)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(.rect)
                            .accessibilityLabel("Clear recent searches")
                    }
                    ForEach(model.recents.queries, id: \.self) { query in
                        HStack(spacing: 0) {
                            searchRow(query, systemImage: "clock")
                            Button {
                                model.recents.remove(query)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Theme.colors.muted)
                                    .frame(width: 44, height: 44, alignment: .trailing)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(query) from recent")
                        }
                    }
                }
                if !model.suggestions.isEmpty {
                    listTitle("Try searching")
                        .frame(minHeight: 44)
                        .padding(.top, model.recents.queries.isEmpty ? 0 : Theme.Spacing.space3)
                    ForEach(model.suggestions, id: \.self) { query in
                        searchRow(query, systemImage: "magnifyingglass", trailingImage: "arrow.up.right")
                    }
                }
            }
            .padding(.top, Theme.Spacing.space3)
            .padding(.bottom, 96)
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
    }

    private func listTitle(_ title: String) -> some View {
        Text(title)
            .textCase(.uppercase)
            .font(Theme.Typography.overline.font)
            .kerning(0.7)
            .foregroundStyle(Theme.colors.muted)
            .accessibilityAddTraits(.isHeader)
    }

    private func searchRow(_ query: String, systemImage: String, trailingImage: String? = nil) -> some View {
        Button {
            typing = false
            Task { await model.submit(query) }
        } label: {
            HStack(spacing: Theme.Spacing.space3) {
                Image(systemName: systemImage)
                    .foregroundStyle(Theme.colors.muted)
                    .frame(width: 20)
                Text(query)
                    .font(.custom(Theme.Typography.family, size: 15))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let trailingImage {
                    Image(systemName: trailingImage)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.colors.muted)
                }
            }
            .frame(minHeight: 48)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Results

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Theme.Spacing.space2) {
                filtersChip
                FilterChip(title: "Department", value: model.filters.departmentTitle, open: openFilters) {
                    clear { $0.narrowing.departments = [] }
                }
                FilterChip(title: "Color", value: model.filters.colorTitle, open: openFilters) {
                    clear { $0.narrowing.colors = [] }
                }
                FilterChip(title: "Price", value: model.filters.narrowing.price?.title, open: openFilters) {
                    clear { $0.narrowing.price = nil }
                }
            }
            .padding(.horizontal, Theme.Spacing.space4)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.top, Theme.Spacing.space3)
    }

    private var filtersChip: some View {
        let active = model.filters.activeCount
        return Button(action: openFilters) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                Text("Filters")
                if active > 0 {
                    Text(String(active))
                        .font(.custom(Theme.Typography.family, size: 11).weight(.bold))
                        .foregroundStyle(Theme.colors.ink)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Theme.colors.lavender, in: .capsule)
                }
            }
            .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
            .padding(.horizontal, Theme.Spacing.space3)
            .chipBackground(active: active > 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(active > 0 ? "Filters and sort, \(active) on" : "Filters and sort")
    }

    @ViewBuilder private var results: some View {
        switch model.phase {
        case .start, .loading:
            ProductGridPlaceholder(layout: layout)
                .padding(.top, Theme.Spacing.space8)
                .accessibilityLabel("Searching")
        case .failed:
            ProfileMessage(title: "Couldn't search", message: "Check your connection and try again.", actionTitle: "Retry") {
                Task { await model.retry() }
            }
        case .loaded where model.products.isEmpty:
            let filtered = !model.filters.narrowing.isEmpty
            ProfileMessage(
                title: "Nothing for “\(model.query)”",
                message: filtered ? "Try fewer filters or another search." : "Try another search.",
                actionTitle: filtered ? "Clear filters" : nil,
                action: filtered ? { clear { $0 = SearchFilters() } } : nil
            )
        case .loaded:
            ProductResultsGrid(
                products: model.products,
                layout: layout,
                source: .search,
                hasMore: model.hasMore,
                loadMoreFailed: model.loadMoreFailed,
                loadMore: { await model.loadMore() }
            ) {
                HStack(spacing: Theme.Spacing.space2) {
                    Text(summary)
                        .font(Theme.Typography.caption.font)
                        .foregroundStyle(Theme.colors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    LayoutPicker(selection: $layout)
                }
                .padding(.leading, 4)
                .padding(.vertical, Theme.Spacing.space2)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private var summary: String {
        let count = model.total == 1 ? "1 result" : "\(model.total.formatted()) results"
        let sort = model.filters.sort == .relevance ? "" : " · \(model.filters.sort.title)"
        return "\(count) for “\(model.query)”\(sort)"
    }

    private func openFilters() {
        typing = false
        draft = model.filters
        filtering = true
    }

    private func clear(_ change: (inout SearchFilters) -> Void) {
        var filters = model.filters
        change(&filters)
        Task { await model.apply(filters) }
    }
}

/// The search field, with ✕ once there is text. It keeps text exactly as typed.
private struct SearchBar: View {
    @Binding var text: String
    /// Whether the field has the keyboard.
    let typing: FocusState<Bool>.Binding
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.colors.text)
                .accessibilityHidden(true)
            TextField("Search products", text: $text, prompt: Text("Search products").foregroundStyle(Theme.colors.muted))
                .font(.custom(Theme.Typography.family, size: 15))
                .foregroundStyle(Theme.colors.text)
                .tint(Theme.colors.lavender)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused(typing)
                .onSubmit(submit)
            if !text.isEmpty {
                Button {
                    text = ""
                    typing.wrappedValue = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(Theme.colors.text)
                        .frame(width: 26, height: 26)
                        .background(Theme.colors.surfaceRaised, in: .circle)
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, text.isEmpty ? 14 : 4)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(Theme.colors.surface, in: .capsule)
        .overlay { Capsule().strokeBorder(Theme.colors.text, lineWidth: 1.5) }
    }
}

/// A filter's chip: its name while off; its value and ✕ on cream while on.
private struct FilterChip: View {
    let title: String
    let value: String?
    let open: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 4) {
                    Text(value ?? title)
                        .font(.custom(Theme.Typography.family, size: 13).weight(value == nil ? .medium : .bold))
                    if value == nil {
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                    }
                }
                .padding(.leading, Theme.Spacing.space3)
                .padding(.trailing, value == nil ? 10 : 4)
                .frame(minHeight: 36)
                .contentShape(.rect)
            }
            .accessibilityLabel(value.map { "\(title): \($0)" } ?? title)
            if value != nil {
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .heavy))
                        .frame(width: 32, height: 36)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Clear \(title.lowercased())")
            }
        }
        .buttonStyle(.plain)
        .chipBackground(active: value != nil)
    }
}

private extension View {
    /// A chip's capsule: cream with ink text while active, dark with a hairline border otherwise.
    func chipBackground(active: Bool) -> some View {
        foregroundStyle(active ? Theme.colors.ink : Theme.colors.text)
            .frame(minHeight: 36)
            .background(active ? Theme.colors.text : Theme.colors.surface, in: .capsule)
            .overlay { Capsule().strokeBorder(active ? Theme.colors.text : Theme.colors.lineStrong) }
            .contentShape(.capsule)
    }
}
