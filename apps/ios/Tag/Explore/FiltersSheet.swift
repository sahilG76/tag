import DesignTokens
import SwiftUI

/// The Filters sheet: Sort, Department and Price, with a live "Show N results". Closing it any way keeps the choices.
struct FiltersSheet: View {
    @Binding var filters: SearchFilters

    @Environment(\.dismiss) private var dismiss
    @State private var count: FilterCount
    @State private var minimum: String
    @State private var maximum: String
    @FocusState private var editingPrice: Bool

    /// - Parameters:
    ///   - filters: The choices, applied by the presenter when the sheet closes.
    ///   - count: The live count for the current search.
    init(filters: Binding<SearchFilters>, count: FilterCount) {
        _filters = filters
        _count = State(initialValue: count)
        var typed: (min: Int?, max: Int?) = (nil, nil)
        if case .range(let min, let max) = filters.wrappedValue.narrowing.price { typed = (min, max) }
        _minimum = State(initialValue: typed.min.map(String.init) ?? "")
        _maximum = State(initialValue: typed.max.map(String.init) ?? "")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header
                SectionTitle("Sort by")
                VStack(spacing: 0) {
                    ForEach(SearchSort.allCases) { sortRow($0) }
                }
                SectionTitle("Department · pick any")
                FlowLayout(spacing: Theme.Spacing.space2) {
                    ForEach(SearchDepartment.allCases) { department in
                        FilterOption(title: department.title, selected: filters.narrowing.departments.contains(department)) {
                            filters.narrowing.departments.formSymmetricDifference([department])
                        }
                    }
                }
                Text("None picked means all departments.")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
                SectionTitle("Price")
                FlowLayout(spacing: Theme.Spacing.space2) {
                    ForEach(PricePreset.allCases) { preset in
                        let selected = filters.narrowing.price == .preset(preset)
                        FilterOption(title: preset.title, selected: selected) {
                            clearTypedPrices()
                            filters.narrowing.price = selected ? nil : .preset(preset)
                        }
                    }
                }
                HStack(spacing: 10) {
                    priceField("Min", label: "Minimum price", text: $minimum)
                    Text("–").foregroundStyle(Theme.colors.muted).accessibilityHidden(true)
                    priceField("Max", label: "Maximum price", text: $maximum)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, Theme.Spacing.space6)
            .padding(.bottom, Theme.Spacing.space4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { showButton }
        .task(id: filters.narrowing) { await count.update(for: filters) }
        .presentationDetents([.height(640), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.colors.surface)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Text("Filters")
                .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Clear all") {
                clearTypedPrices()
                filters = SearchFilters()
            }
            .buttonStyle(.plain)
            .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
            .foregroundStyle(filters.activeCount > 0 ? Theme.colors.text : Theme.colors.muted)
            .frame(minHeight: 44)
            .disabled(filters.activeCount == 0)
        }
    }

    private func sortRow(_ sort: SearchSort) -> some View {
        let selected = filters.sort == sort
        return Button {
            filters.sort = sort
        } label: {
            HStack {
                Text(sort.title)
                    .font(.custom(Theme.Typography.family, size: 15).weight(selected ? .bold : .regular))
                    .foregroundStyle(Theme.colors.text)
                Spacer()
                Circle()
                    .strokeBorder(selected ? Theme.colors.text : Theme.colors.muted, lineWidth: selected ? 6 : 1.5)
                    .frame(width: 20, height: 20)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func priceField(_ placeholder: String, label: String, text: Binding<String>) -> some View {
        HStack(spacing: 4) {
            Text("$").foregroundStyle(Theme.colors.muted).accessibilityHidden(true)
            TextField(placeholder, text: Binding(get: { text.wrappedValue }, set: { typed in
                guard typed != text.wrappedValue else { return }
                text.wrappedValue = typed
                filters.narrowing.price = .range(minimum: minimum, maximum: maximum)
            }))
            .keyboardType(.numberPad)
            .focused($editingPrice)
            .foregroundStyle(Theme.colors.text)
            .tint(Theme.colors.lavender)
            .accessibilityLabel(label)
            .onChange(of: text.wrappedValue) { _, typed in
                let digits = PriceFilter.digits(typed)
                if digits != typed { text.wrappedValue = digits }
            }
        }
        .font(.custom(Theme.Typography.family, size: 15))
        .padding(.horizontal, Theme.Spacing.space3)
        .frame(minHeight: 44)
        .background(Theme.colors.ground, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.colors.lineStrong) }
    }

    private var showButton: some View {
        Button {
            dismiss()
        } label: {
            Text(count.buttonTitle(for: filters))
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.ink)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.lavender, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.vertical, Theme.Spacing.space3)
        .background(Theme.colors.surface)
    }

    private func clearTypedPrices() {
        editingPrice = false
        minimum = ""
        maximum = ""
    }
}

private struct SectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .textCase(.uppercase)
            .font(Theme.Typography.overline.font)
            .kerning(0.7)
            .foregroundStyle(Theme.colors.muted)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct FilterOption: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
                .foregroundStyle(selected ? Theme.colors.ink : Theme.colors.text)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(selected ? Theme.colors.text : Theme.colors.surface, in: .capsule)
                .overlay { Capsule().strokeBorder(selected ? Theme.colors.text : Theme.colors.lineStrong) }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
