#if DEBUG
import DesignTokens
import Nuke
import SwiftUI

/// The profile editing design over fake data, opened with the launch argument `-editProfileMockup <state>`.
/// Every control works, and nothing reaches the API.
struct EditProfileMockup: View {
    /// What the mockup shows first.
    enum State: String {
        case entryOnProfile
        case entryInSettings
        case settings
        case settingsWithProfile
        case edit
        case photoActions
        case photoRemoved
        case usernameTaken
        case saving
        case saveFailed
        case discard
        case saved
        case taste
        case tasteTooFew
        case tasteSaveFailed

        /// The state named by the launch argument, if any.
        static var launched: State? {
            UserDefaults.standard.string(forKey: "editProfileMockup").flatMap(State.init(rawValue:))
        }
    }

    private enum Sheet: Identifiable {
        case profile
        case taste

        var id: Self { self }
    }

    let state: State
    @SwiftUI.State private var account = MockAccount()
    @SwiftUI.State private var tags: TagStore
    @SwiftUI.State private var sheet: Sheet?
    @SwiftUI.State private var revision = 0

    init(state: State) {
        self.state = state
        _tags = SwiftUI.State(initialValue: TagStore(
            backend: APITaggingBackend(api: APIStore()),
            boards: BoardsModel(backend: MockBoards()),
            sharePrompt: SharePrompt(accountID: nil)
        ))
    }

    var body: some View {
        TabView(selection: .constant(AppTab.profile)) {
            Tab("Friends", systemImage: "person.2", value: AppTab.friends) { Theme.colors.ground }
            Tab("Explore", systemImage: "safari", value: AppTab.explore) { Theme.colors.ground }
            Tab("Profile", systemImage: "square.grid.2x2", value: AppTab.profile) { root.id(revision) }
        }
        .tint(Theme.colors.text)
        .environment(tags)
        .environment(tags.boards)
        .environment(RecentlyViewed(accountID: nil))
        .tagging(tags)
        .preferredColorScheme(.dark)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .profile: EditProfileView(model: profileModel) { close(saved: $0, toast: "Profile saved") }
            case .taste: tasteView
            }
        }
        .task {
            switch state {
            case .entryOnProfile, .entryInSettings, .settings, .settingsWithProfile: break
            case .saved: tags.post(.success("Profile saved"))
            case .taste, .tasteTooFew, .tasteSaveFailed: sheet = .taste
            default: sheet = .profile
            }
        }
    }

    @ViewBuilder private var root: some View {
        switch state {
        case .settings, .settingsWithProfile, .taste, .tasteTooFew, .tasteSaveFailed:
            NavigationStack(path: .constant([state.rawValue])) {
                Theme.colors.ground
                    .navigationDestination(for: String.self) { _ in SettingsView(profile: account.current, editing: editing) }
            }
        default:
            ProfileScreen(backend: MockBoards(), boards: tags.boards, account: account, editing: editing) {}
        }
    }

    private var editing: ProfileEditing {
        ProfileEditing(
            entry: state == .entryInSettings || state == .settingsWithProfile ? .settings : .profile,
            editProfile: { sheet = .profile },
            editTaste: { sheet = .taste }
        )
    }

    private func close(saved: Bool, toast: String) {
        sheet = nil
        guard saved else { return }
        revision += 1
        tags.post(.success(toast))
    }

    private var profileModel: EditProfileModel {
        let saved = EditProfileModel.Fields(
            name: account.current.name,
            username: account.current.username ?? "",
            pronouns: account.current.pronouns ?? "",
            photo: account.current.photoKey.map { .saved(key: $0) } ?? .none
        )
        var typed = saved
        var status = MakeProfileModel.UsernameStatus.empty
        switch state {
        case .photoRemoved: typed.photo = .none
        case .usernameTaken:
            typed.username = "maya"
            status = MockAccount.taken
        case .saving, .saveFailed, .discard:
            typed.name = "maya ortiz-lee"
            typed.username = "mayaol"
            status = .available
        default: break
        }
        let model = EditProfileModel(
            saved: saved,
            fields: typed,
            usernameStatus: status,
            isSaving: state == .saving,
            saveError: state == .saveFailed ? MakeProfileModel.saveFailedMessage : nil,
            check: { $0 == "maya" ? MockAccount.taken : .available },
            commit: { fields in
                try? await Task.sleep(for: .seconds(1))
                account.apply(fields)
                return true
            }
        )
        model.choosingPhotoAction = state == .photoActions
        model.confirmingDiscard = state == .discard
        return model
    }

    private var tasteView: some View {
        let picks = Set(["Minimal", "Quiet luxury", "Workwear", "Scandi", "Tops", "Shoes", "Home"])
        var shown = picks
        if state == .tasteTooFew { shown = Set(picks.sorted().prefix(3)) }
        if state == .tasteSaveFailed { shown.insert("Vintage") }
        return EditTasteView(
            model: PickTasteModel(backend: account, picked: shown, browse: [.womenswear, .unisex]),
            savedPicks: picks,
            saveError: state == .tasteSaveFailed ? PickTasteModel.saveFailedMessage : nil,
            commit: {
                try? await Task.sleep(for: .seconds(1))
                return true
            },
            close: { close(saved: $0, toast: "Taste picks saved") }
        )
    }
}

@MainActor
private final class MockAccount: AccountBackend {
    static let taken = MakeProfileModel.UsernameStatus.taken(suggestions: ["maya.ortiz", "maya_o", "mayaortiz1"])
    static let labels: [TasteLabel] = styles.map { TasteLabel(id: $0, name: $0, kind: .style) }
        + categories.map { TasteLabel(id: $0, name: $0, kind: .category) }
    private static let styles = ["Minimal", "Streetwear", "Vintage", "Workwear", "Quiet luxury", "Y2K", "Preppy", "Old money", "Athleisure", "Boho", "Tailored", "Gorpcore", "Scandi", "Parisian", "Coastal", "Cottagecore", "Grunge", "Punk", "Goth", "Skater", "Normcore", "Techwear"]
    private static let categories = ["Tops", "Bottoms", "Shoes", "Bags", "Jewelry", "Outerwear", "Home", "Beauty"]

    private(set) var current = AccountProfile(name: "maya ortiz", username: "mayaortiz", pronouns: "she/her", photoKey: "mock/first")
    private var photoCount = 0

    init() { show(Self.photo, at: "mock/first") }

    func apply(_ fields: EditProfileModel.Fields) {
        let key: String?
        switch fields.photo {
        case .none: key = nil
        case .saved(let saved): key = saved
        case .picked(let image):
            photoCount += 1
            key = "mock/\(photoCount)"
            show(image, at: "mock/\(photoCount)")
        }
        current = AccountProfile(
            name: fields.name,
            username: MakeProfileModel.normalized(fields.username),
            pronouns: fields.pronouns.isEmpty ? nil : fields.pronouns,
            photoKey: key
        )
    }

    private func show(_ image: UIImage, at key: String) {
        for width in [ProfileAvatar.PhotoWidth.small, .medium] {
            guard let request = ProfileAvatar.imageRequest(photoKey: key, width: width) else { continue }
            ImagePipeline.shared.cache.storeCachedImage(ImageContainer(image: image), for: request, caches: [.memory])
        }
    }

    private static var photo: UIImage {
        let size = CGSize(width: 480, height: 480)
        return UIGraphicsImageRenderer(size: size).image { context in
            let canvas = context.cgContext
            UIColor(red: 0.95, green: 0.72, blue: 0.55, alpha: 1).setFill()
            canvas.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.99, green: 0.91, blue: 0.75, alpha: 1).setFill()
            canvas.fillEllipse(in: CGRect(x: 150, y: 110, width: 180, height: 180))
            UIColor(red: 0.45, green: 0.52, blue: 0.42, alpha: 1).setFill()
            canvas.fillEllipse(in: CGRect(x: -140, y: 270, width: 480, height: 420))
            UIColor(red: 0.27, green: 0.35, blue: 0.31, alpha: 1).setFill()
            canvas.fillEllipse(in: CGRect(x: 160, y: 310, width: 520, height: 420))
        }
    }

    func profile() async throws -> AccountProfile { current }
    func usernameAvailability(_ username: String) async throws -> UsernameAvailability { .available }
    func setUsername(_ username: String, name: String) async throws -> UsernameUpdate { .saved(madeProfile: false) }
    func updateProfile(_ patch: ProfilePatch) async throws {}
    func uploadPhoto(_ jpeg: Data) async throws -> String { "" }
    func onboardingLabels() async throws -> [TasteLabel] { Self.labels }
    func saveTaste(labelIDs: [String], browseLean: [Department]?) async throws {}
}

private struct MockBoards: BoardsBackend {
    private static let blurs = ["LEHV6nWB2yk8pyo0adR*.7kCMdnj", "LGF5]+Yk^6#M@-5c,1J5@[or[Q6.", "L6PZfSi_.AyE_3t7t7R**0o#DgR4", "LKO2?U%2Tw=w]~RBVZRi};RPxuwH"]

    private static let all: [BoardSummary] = [
        ("summer linen", BoardVisibility.friends, 7),
        ("desk setup", .private, 4),
        ("shoes to try", .friends, 12),
        ("gifts for dad", .private, 3),
    ].enumerated().map { index, board in
        BoardSummary(id: board.0, name: board.0, visibility: board.1, tagCount: board.2, cover: (0..<3).map {
            ProductImage(key: "mock", width: 4, height: 5, blurhash: blurs[(index + $0) % blurs.count])
        })
    }

    func boards(sort: BoardSort) async throws -> [BoardSummary] { Self.all }
    func createBoard(name: String) async throws -> BoardSummary { throw BoardsError.unexpectedResponse }
    func setVisibility(_ visibility: BoardVisibility, of boardID: String) async throws -> BoardSummary { throw BoardsError.unexpectedResponse }
    func deleteBoard(_ boardID: String) async throws {}
    func moveBoard(_ boardID: String, after afterID: String?) async throws {}
    func board(_ boardID: String) async throws -> BoardContents { throw BoardsError.unexpectedResponse }
    func addTags(_ tagIDs: [String], to boardID: String) async throws -> Int { 0 }
    func removeTag(_ tagID: String, from boardID: String) async throws {}
    func moveTag(_ tagID: String, on boardID: String, after afterID: String?) async throws {}
    func tags(after cursor: String?) async throws -> SavedTagsPage { SavedTagsPage(tags: [], nextCursor: nil) }
    func search(_ query: String) async throws -> ProfileSearchResults { ProfileSearchResults(tags: [], boards: []) }
}
#endif
