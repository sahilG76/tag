import Foundation
import Observation

/// Pick your taste, and Your style later: 5+ picks with at least one style and one category, and an optional browse lean.
@MainActor
@Observable
final class PickTasteModel {
    /// Where the picks are made.
    enum Purpose {
        /// Pick your taste, moving onboarding on. Saved picks, when there are any, join in once they load.
        case onboarding
        /// Your style, starting from the saved picks.
        case editing
    }

    /// A choice under "What do you usually browse?".
    enum BrowseOption: String, CaseIterable, Identifiable {
        case menswear = "Menswear"
        case womenswear = "Womenswear"
        case unisex = "Unisex"
        case everything = "Everything"

        var id: Self { self }

        var department: Department? {
            switch self {
            case .menswear: .men
            case .womenswear: .women
            case .unisex: .unisex
            case .everything: nil
            }
        }
    }

    /// The fewest picks the API accepts.
    static let minimumPicks = 5
    /// Red inline copy when the labels can't load.
    static let loadFailedMessage = "Couldn't load styles. Try again."
    /// Red inline copy when saving fails.
    static let saveFailedMessage = "Couldn't save your picks. Try again."

    private(set) var labels: [TasteLabel] = []
    private(set) var isLoading = true
    private(set) var loadError: String?
    private(set) var picked: Set<String> = []
    private(set) var browse: Set<BrowseOption> = []
    private(set) var isSaving = false
    private(set) var saveError: String?

    private var savedPicks: Set<String> = []
    private var savedLean: [Department]?

    @ObservationIgnored private let backend: any AccountBackend
    @ObservationIgnored private let purpose: Purpose
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent, [String: String]) -> Void

    /// - Parameters:
    ///   - backend: The onboarding calls.
    ///   - purpose: Whether this is onboarding or a later edit.
    ///   - capture: Sends an analytics event.
    init(
        backend: any AccountBackend,
        purpose: Purpose = .onboarding,
        capture: @escaping @MainActor (AnalyticsEvent, [String: String]) -> Void = { Analytics.capture($0, properties: $1) }
    ) {
        self.backend = backend
        self.purpose = purpose
        self.capture = capture
    }

    var styles: [TasteLabel] { labels.filter { $0.kind == .style } }
    var categories: [TasteLabel] { labels.filter { $0.kind == .category } }

    private var pickedLabels: [TasteLabel] { labels.filter { picked.contains($0.id) } }

    /// The picks meet the API's rules.
    var isValid: Bool {
        let chosen = pickedLabels
        return chosen.count >= Self.minimumPicks && chosen.contains { $0.kind == .style } && chosen.contains { $0.kind == .category }
    }

    /// The picks or the lean differ from the saved ones. No choice and Everything are the same lean.
    var hasChanges: Bool { picked != savedPicks || browseLean != savedLean }

    /// Continue, or Save when editing, is enabled. Editing also needs a change.
    var canContinue: Bool { isValid && !isSaving && (purpose == .onboarding || hasChanges) }

    /// The counter above Continue.
    var counterText: String {
        let chosen = pickedLabels
        if chosen.count < Self.minimumPicks {
            return "\(chosen.count) picked · \(Self.minimumPicks - chosen.count) more to go"
        }
        if !chosen.contains(where: { $0.kind == .style }) { return "\(chosen.count) picked · pick a style too" }
        if !chosen.contains(where: { $0.kind == .category }) { return "\(chosen.count) picked · pick something you shop for" }
        return "\(chosen.count) picked — nice."
    }

    /// Loads the labels to pick from and the saved picks.
    ///
    /// Onboarding shows the labels without waiting for the saved picks, and goes on without them if they can't load.
    func load() async {
        isLoading = true
        loadError = nil
        async let saved = backend.savedTaste()
        do {
            labels = try await backend.onboardingLabels()
            switch purpose {
            case .onboarding:
                isLoading = false
                if let taste = try? await saved, !taste.labelIDs.isEmpty { show(taste) }
            case .editing:
                show(try await saved)
                isLoading = false
            }
        } catch {
            guard !Task.isCancelled else { return }
            loadError = Self.loadFailedMessage
        }
    }

    /// Turns the saved picks on, keeping anything picked while they loaded. With no lean saved, Everything is on.
    private func show(_ saved: SavedTaste) {
        savedPicks = Set(saved.labelIDs).intersection(labels.map(\.id))
        picked.formUnion(savedPicks)
        let options = saved.browseLean.map { lean in
            Set(BrowseOption.allCases.filter { $0.department.map(lean.contains) ?? false })
        } ?? [.everything]
        savedLean = Self.lean(of: options)
        if browse.isEmpty { browse = options }
    }

    /// Picks or unpicks a label.
    func toggle(_ label: TasteLabel) {
        if picked.remove(label.id) == nil { picked.insert(label.id) }
    }

    /// Picks or unpicks a browse option. Everything stands alone: picking it clears the others, and picking another clears it.
    func toggle(_ option: BrowseOption) {
        if browse.remove(option) != nil { return }
        if option == .everything {
            browse = [.everything]
        } else {
            browse.remove(.everything)
            browse.insert(option)
        }
    }

    /// The lean to save: `nil` for none or Everything.
    var browseLean: [Department]? { Self.lean(of: browse) }

    private static func lean(of options: Set<BrowseOption>) -> [Department]? {
        let departments = BrowseOption.allCases.filter(options.contains).compactMap(\.department)
        return departments.isEmpty ? nil : departments
    }

    /// Saves the picks. In onboarding, that also moves on to Add friends.
    ///
    /// - Returns: `true` when saved; otherwise the screen shows why.
    func save() async -> Bool {
        guard canContinue else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            try await backend.saveTaste(labelIDs: pickedLabels.map(\.id), browseLean: browseLean)
            if purpose == .onboarding { try await backend.setOnboardingStep(.friends) }
        } catch {
            if !Task.isCancelled { saveError = Self.saveFailedMessage }
            return false
        }
        capture(.tasteSaved, ["picks": String(picked.count)])
        if purpose == .onboarding { capture(.onboardingStepCompleted, ["step": "taste"]) }
        return true
    }
}
