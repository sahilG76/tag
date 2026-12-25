import Foundation

/// How search results are ordered. Raw values are the API's.
enum SearchSort: String, CaseIterable, Identifiable, Sendable {
    case relevance
    case priceAscending = "price_asc"
    case priceDescending = "price_desc"
    case newest

    var id: Self { self }

    /// The name shown on the Filters sheet and beside the result count.
    var title: String {
        switch self {
        case .relevance: "Relevance"
        case .priceAscending: "Price: low to high"
        case .priceDescending: "Price: high to low"
        case .newest: "Newest"
        }
    }
}

/// A department to search in. Raw values are the API's.
enum SearchDepartment: String, CaseIterable, Identifiable, Sendable {
    case men
    case women
    case unisex

    var id: Self { self }

    /// The name shown on chips, e.g. `Men's`.
    var title: String { ProductDetail.departmentName(rawValue) }
}

/// A color to search for: the one in a product's main photo. Raw values are the API's.
enum SearchColor: String, CaseIterable, Identifiable, Sendable {
    case black
    case white
    case gray
    case beige
    case brown
    case red
    case pink
    case orange
    case yellow
    case green
    case blue
    case purple
    case multicolor

    var id: Self { self }

    /// The name shown on chips, e.g. `Black`.
    var title: String { rawValue.capitalized }
}

/// A ready-made price range. Raw values are the API's.
enum PricePreset: String, CaseIterable, Identifiable, Sendable {
    case under50 = "under_50"
    case from50To100 = "50_100"
    case from100To200 = "100_200"
    case over200 = "200_plus"

    var id: Self { self }

    /// The name shown on chips, e.g. `$50–$100`.
    var title: String {
        switch self {
        case .under50: "Under $50"
        case .from50To100: "$50–$100"
        case .from100To200: "$100–$200"
        case .over200: "$200+"
        }
    }
}

/// The Price filter: a preset, or a minimum and maximum in whole dollars.
enum PriceFilter: Hashable, Sendable {
    case preset(PricePreset)
    /// At least one end is set, and the minimum is never above the maximum.
    case range(min: Int?, max: Int?)

    /// The most digits a typed price keeps.
    static let maxDigits = 6

    /// Builds a range from typed prices, putting them in order when the minimum is above the maximum.
    ///
    /// - Parameters:
    ///   - minimum: What the Min field holds.
    ///   - maximum: What the Max field holds.
    /// - Returns: The range, or `nil` when both are empty.
    static func range(minimum: String, maximum: String) -> PriceFilter? {
        let low = Int(digits(minimum))
        let high = Int(digits(maximum))
        if let low, let high { return .range(min: min(low, high), max: max(low, high)) }
        return low == nil && high == nil ? nil : .range(min: low, max: high)
    }

    /// Keeps only a typed price's digits, at most ``maxDigits``.
    static func digits(_ text: String) -> String {
        String(text.filter { ("0"..."9").contains($0) }.prefix(maxDigits))
    }

    /// The name shown on the Price chip.
    var title: String {
        switch self {
        case .preset(let preset): preset.title
        case .range(let min?, let max?): "$\(min)–$\(max)"
        case .range(let min?, nil): "$\(min)+"
        case .range(nil, let max?): "Up to $\(max)"
        case .range(nil, nil): "Price"
        }
    }
}

/// What narrows and orders search results.
struct SearchFilters: Hashable, Sendable {
    /// The filters that change which products match, and so their count. Sort doesn't.
    struct Narrowing: Hashable, Sendable {
        var departments: Set<SearchDepartment> = []
        var colors: Set<SearchColor> = []
        var price: PriceFilter?

        var isEmpty: Bool { departments.isEmpty && colors.isEmpty && price == nil }
    }

    var sort: SearchSort = .relevance
    var narrowing = Narrowing()

    /// How many of Sort, Department, Color and Price are set, for the Filters chip's badge.
    var activeCount: Int {
        [sort != .relevance, !narrowing.departments.isEmpty, !narrowing.colors.isEmpty, narrowing.price != nil]
            .count { $0 }
    }

    /// The Department chip's value, e.g. `Men's +1`, or `nil` when none is picked.
    var departmentTitle: String? {
        Self.title(of: SearchDepartment.allCases.filter(narrowing.departments.contains).map(\.title))
    }

    /// The Color chip's value, e.g. `Black +1`, or `nil` when none is picked.
    var colorTitle: String? {
        Self.title(of: SearchColor.allCases.filter(narrowing.colors.contains).map(\.title))
    }

    private static func title(of picked: [String]) -> String? {
        guard let first = picked.first else { return nil }
        return picked.count == 1 ? first : "\(first) +\(picked.count - 1)"
    }
}
