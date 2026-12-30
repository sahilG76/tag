import DesignTokens
import SwiftUI

/// A section of the Filters sheet, in order.
enum FilterSection: Identifiable {
    case sort
    case department
    case color
    case price

    var id: Self { self }
}

/// The Filters sheet: Sort, Department, Color and Price, with a live "Show N results". Closing it any way keeps the choices.
struct FiltersSheet: View {
    @Binding var filters: SearchFilters
    private let section: FilterSection

    @Environment(\.dismiss) private var dismiss
    @State private var count: FilterCount
    @State private var minimum: String
    @State private var maximum: String
    @FocusState private var editingPrice: Bool

    /// - Parameters:
    ///   - filters: The choices, applied by the presenter when the sheet closes.
    ///   - section: The section to open at.
    ///   - count: The live count for the current search.
    init(filters: Binding<SearchFilters>, section: FilterSection, count: FilterCount) {
        _filters = filters
        self.section = section
        _count = State(initialValue: count)
        var typed: (min: Int?, max: Int?) = (nil, nil)
        if case .range(let min, let max) = filters.wrappedValue.narrowing.price { typed = (min, max) }
        _minimum = State(initialValue: typed.min.map(String.init) ?? "")
        _maximum = State(initialValue: typed.max.map(String.init) ?? "")
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle("Sort by").id(FilterSection.sort)
                    VStack(spacing: 0) {
                        ForEach(SearchSort.allCases) { sortRow($0) }
                    }
                    SectionTitle("Department · pick any").id(FilterSection.department)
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
                    SectionTitle("Color · pick any").id(FilterSection.color)
                    FlowLayout(spacing: Theme.Spacing.space2) {
                        ForEach(SearchColor.allCases) { color in
                            let selected = filters.narrowing.colors.contains(color)
                            FilterOption(title: color.title, selected: selected, swatch: ColorSwatch(color: color)) {
                                filters.narrowing.colors.formSymmetricDifference([color])
                            }
                        }
                    }
                    SectionTitle("Price").id(FilterSection.price)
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
                .padding(.top, 10)
                .padding(.bottom, Theme.Spacing.space4)
            }
            .onAppear {
                if section != .sort { scroll.scrollTo(section, anchor: .top) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .top, spacing: 0) { header }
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
        .padding(.horizontal, 20)
        .padding(.top, Theme.Spacing.space6)
        .background(Theme.colors.surface)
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
    var swatch: ColorSwatch?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                swatch
                Text(title)
                    .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
            }
            .foregroundStyle(selected ? Theme.colors.ink : Theme.colors.text)
            .padding(.leading, swatch == nil ? 14 : 10)
            .padding(.trailing, 14)
            .frame(minHeight: 36)
            .background(selected ? Theme.colors.text : Theme.colors.surface, in: .capsule)
            .overlay { Capsule().strokeBorder(selected ? Theme.colors.text : Theme.colors.lineStrong) }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A dot of a search color beside its name. VoiceOver reads only the name.
private struct ColorSwatch: View {
    let color: SearchColor
    @ScaledMetric(relativeTo: .largeTitle) private var size = 16.0

    var body: some View {
        Circle()
            .fill(fill)
            .strokeBorder(Theme.colors.muted, lineWidth: 1)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var fill: AnyShapeStyle {
        switch color {
        case .black: Self.solid(0x0D0D0D)
        case .white: Self.solid(0xFFFFFF)
        case .gray: Self.solid(0x8E8E8E)
        case .beige: Self.solid(0xD9C6A5)
        case .brown: Self.solid(0x6F4A2F)
        case .red: Self.solid(0xC4262E)
        case .pink: Self.solid(0xF29BB7)
        case .orange: Self.solid(0xEE7B30)
        case .yellow: Self.solid(0xF2CB3E)
        case .green: Self.solid(0x3F7D4A)
        case .blue: Self.solid(0x2F62B5)
        case .purple: Self.solid(0x7B4BA6)
        case .multicolor: AnyShapeStyle(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple, .red], center: .center))
        }
    }

    private static func solid(_ hex: UInt32) -> AnyShapeStyle {
        let channel = { (shift: UInt32) in Double((hex >> shift) & 0xFF) / 255 }
        return AnyShapeStyle(Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0)))
    }
}
