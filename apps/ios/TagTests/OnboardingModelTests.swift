import APIClient
import Foundation
import Testing
import UIKit

@testable import Tag

private struct BackendFailure: Error {}

@MainActor
private final class FakeAccountBackend: AccountBackend {
    var profileResult: Result<AccountProfile, any Error> = .success(AccountProfile(name: "Alex Rivera", username: nil, pronouns: nil, photoKey: nil))
    var availability: [String: UsernameAvailability] = [:]
    var setUsernameResult: Result<UsernameUpdate, any Error> = .success(.saved)
    var updateResult: Result<Void, any Error> = .success(())
    var uploadResult: Result<String, any Error> = .success("u/1/abc")
    var labels: [TasteLabel] = []
    var saveTasteResult: Result<Void, any Error> = .success(())

    var whileChecking: (() -> Void)?
    private(set) var checked: [String] = []
    private(set) var usernamesSet: [(username: String, name: String)] = []
    private(set) var updates: [(name: String?, pronouns: String?, photoKey: String?, step: Components.Schemas.OnboardingStep?)] = []
    private(set) var tastes: [(ids: [String], lean: [Department]?)] = []

    func profile() async throws -> AccountProfile { try profileResult.get() }

    func usernameAvailability(_ username: String) async throws -> UsernameAvailability {
        checked.append(username)
        whileChecking?()
        return availability[username] ?? .available
    }

    func setUsername(_ username: String, name: String) async throws -> UsernameUpdate {
        usernamesSet.append((username, name))
        return try setUsernameResult.get()
    }

    func updateProfile(name: String?, pronouns: String?, photoKey: String?, onboardingStep: Components.Schemas.OnboardingStep?) async throws {
        updates.append((name, pronouns, photoKey, onboardingStep))
        try updateResult.get()
    }

    func uploadPhoto(_ jpeg: Data) async throws -> String { try uploadResult.get() }

    func onboardingLabels() async throws -> [TasteLabel] { labels }

    func saveTaste(labelIDs: [String], browseLean: [Department]?) async throws {
        tastes.append((labelIDs, browseLean))
        try saveTasteResult.get()
    }
}

@MainActor
private final class EventLog {
    var events: [(AnalyticsEvent, [String: String])] = []
    func capture(_ event: AnalyticsEvent, _ properties: [String: String]) { events.append((event, properties)) }
}

@MainActor
struct MakeProfileModelTests {
    private let backend = FakeAccountBackend()
    private let log = EventLog()

    private func makeModel() -> MakeProfileModel {
        MakeProfileModel(backend: backend, capture: log.capture)
    }

    @Test func prefillsTheNameFromSignIn() async {
        let model = makeModel()
        await model.load()
        #expect(model.name == "Alex Rivera")
        #expect(model.username.isEmpty)
        #expect(!model.isLoading)
    }

    @Test func resumingPrefillsTheSavedUsernameAndPronouns() async {
        backend.profileResult = .success(AccountProfile(name: "Alex", username: "alex", pronouns: "they/them", photoKey: nil))
        let model = makeModel()
        await model.load()
        #expect(model.username == "alex")
        #expect(model.pronouns == "they/them")
    }

    @Test func normalizesTheUsernameLikeTheAPI() {
        let model = makeModel()
        model.username = "  @Alex.K "
        #expect(model.normalizedUsername == "alex.k")
    }

    @Test(arguments: ["al", "this_is_twenty_one_ch", "alex!", "álex", "a-b", "Alex"])
    func rejectsUsernamesThatBreakTheRules(_ username: String) {
        #expect(!MakeProfileModel.followsRules(username))
    }

    @Test(arguments: ["abc", "alex.k_9", "twenty_characters_ok"])
    func acceptsUsernamesThatFollowTheRules(_ username: String) {
        #expect(MakeProfileModel.followsRules(username))
    }

    @Test func aRuleBreakingUsernameIsInvalidWithoutAnAPICall() async {
        let model = makeModel()
        model.username = "al"
        model.usernameChanged()
        await model.checkUsername()
        #expect(model.usernameStatus == .invalid)
        #expect(backend.checked.isEmpty)
    }

    @Test func aTakenUsernameShowsSuggestions() async {
        backend.availability["alex"] = .taken(suggestions: ["alex1", "alex.r"])
        let model = makeModel()
        model.username = "alex"
        model.usernameChanged()
        #expect(model.usernameStatus == .checking)
        await model.checkUsername()
        #expect(model.usernameStatus == .taken(suggestions: ["alex1", "alex.r"]))
    }

    @Test func aSuggestionFillsTheFieldAndIsChecked() async {
        let model = makeModel()
        await model.useSuggestion("alex.r")
        #expect(model.username == "alex.r")
        #expect(model.usernameStatus == .available)
    }

    @Test func dropsAnAnswerForAUsernameEditedSince() async {
        let model = makeModel()
        backend.availability["alex"] = .taken(suggestions: [])
        backend.whileChecking = { model.username = "alex2" }
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(model.usernameStatus == .checking)
    }

    @Test func continueNeedsANameAndAnAvailableUsername() async {
        let model = makeModel()
        await model.load()
        #expect(!model.canContinue)
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(model.canContinue)
        model.name = "   "
        #expect(!model.canContinue)
    }

    @Test func savingMakesTheProfileAndMovesOnToTaste() async {
        let model = makeModel()
        await model.load()
        model.name = " Alex "
        model.username = "Alex"
        model.pronouns = " they/them "
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.usernamesSet.map(\.username) == ["alex"])
        #expect(backend.usernamesSet.map(\.name) == ["Alex"])
        #expect(backend.updates.count == 1)
        #expect(backend.updates.first?.name == "Alex")
        #expect(backend.updates.first?.pronouns == "they/them")
        #expect(backend.updates.first?.photoKey == nil)
        #expect(backend.updates.first?.step == .taste)
        #expect(log.events.map(\.0) == [.signedUp, .onboardingStepCompleted])
    }

    @Test func savingWithoutPronounsLeavesThemOut() async {
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.updates.first?.pronouns == nil)
    }

    @Test func resumingDoesNotCountAsASignUp() async {
        backend.profileResult = .success(AccountProfile(name: "Alex", username: "alex", pronouns: nil, photoKey: nil))
        let model = makeModel()
        await model.load()
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(log.events.map(\.0) == [.onboardingStepCompleted])
    }

    @Test func aUsernameTakenWhileSavingShowsSuggestionsAndStays() async {
        backend.setUsernameResult = .success(.taken(suggestions: ["alex2"]))
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save() == false)
        #expect(model.usernameStatus == .taken(suggestions: ["alex2"]))
        #expect(backend.updates.isEmpty)
    }

    @Test func aFailedSaveShowsARedInlineError() async {
        backend.updateResult = .failure(BackendFailure())
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save() == false)
        #expect(model.saveError == MakeProfileModel.saveFailedMessage)
        #expect(log.events.isEmpty)
    }

    @Test func anUploadedPhotoIsSavedWithTheProfile() async throws {
        let model = makeModel()
        await model.load()
        await model.pickPhoto(try #require(Self.pngData()))
        guard case .uploaded(_, let key) = model.photo else {
            Issue.record("photo not uploaded: \(model.photo)")
            return
        }
        #expect(key == "u/1/abc")
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.updates.first?.photoKey == "u/1/abc")
    }

    @Test func anUnreadablePhotoFails() async {
        let model = makeModel()
        await model.pickPhoto(Data("not an image".utf8))
        #expect(model.photo == .failed)
    }

    @Test func aFailedUploadFails() async throws {
        backend.uploadResult = .failure(AccountError.photoUploadFailed)
        let model = makeModel()
        await model.pickPhoto(try #require(Self.pngData()))
        #expect(model.photo == .failed)
    }

    @Test func aFailedLoadOffersRetry() async {
        backend.profileResult = .failure(BackendFailure())
        let model = makeModel()
        await model.load()
        #expect(model.loadFailed)
    }

    private static func pngData() -> Data? {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }.pngData()
    }
}

@MainActor
struct PickTasteModelTests {
    private let backend = FakeAccountBackend()
    private let log = EventLog()

    private static let styles = (1...6).map { TasteLabel(id: "s\($0)", name: "Style \($0)", kind: .style) }
    private static let categories = (1...3).map { TasteLabel(id: "c\($0)", name: "Category \($0)", kind: .category) }

    private func loadedModel() async -> PickTasteModel {
        backend.labels = Self.styles + Self.categories
        let model = PickTasteModel(backend: backend, capture: log.capture)
        await model.load()
        return model
    }

    @Test func splitsLabelsIntoStylesAndCategories() async {
        let model = await loadedModel()
        #expect(model.styles == Self.styles)
        #expect(model.categories == Self.categories)
    }

    @Test func countsDownToFivePicks() async {
        let model = await loadedModel()
        #expect(model.counterText == "0 picked · 5 more to go")
        Self.styles.prefix(3).forEach(model.toggle)
        #expect(model.counterText == "3 picked · 2 more to go")
        #expect(!model.canContinue)
    }

    @Test func needsACategoryAmongFivePicks() async {
        let model = await loadedModel()
        Self.styles.prefix(5).forEach(model.toggle)
        #expect(!model.isValid)
        #expect(model.counterText == "5 picked · pick something you shop for")
        model.toggle(Self.categories[0])
        #expect(model.isValid)
        #expect(model.counterText == "6 picked — nice.")
    }

    @Test func needsAStyleAmongFivePicks() async {
        backend.labels = Self.styles + (1...5).map { TasteLabel(id: "c\($0)", name: "C\($0)", kind: .category) }
        let model = PickTasteModel(backend: backend, capture: log.capture)
        await model.load()
        model.categories.forEach(model.toggle)
        #expect(!model.isValid)
        #expect(model.counterText == "5 picked · pick a style too")
    }

    @Test func togglingTwiceUnpicks() async {
        let model = await loadedModel()
        model.toggle(Self.styles[0])
        model.toggle(Self.styles[0])
        #expect(model.picked.isEmpty)
    }

    @Test func everythingStandsAlone() async {
        let model = await loadedModel()
        model.toggle(.menswear)
        model.toggle(.unisex)
        #expect(model.browseLean == [.men, .unisex])
        model.toggle(.everything)
        #expect(model.browse == [.everything])
        #expect(model.browseLean == nil)
        model.toggle(.womenswear)
        #expect(model.browse == [.womenswear])
        #expect(model.browseLean == [.women])
    }

    @Test func savesPicksAndLeanThenMovesOnToAddFriends() async {
        let model = await loadedModel()
        Self.styles.prefix(4).forEach(model.toggle)
        model.toggle(Self.categories[1])
        model.toggle(.womenswear)
        #expect(await model.save())
        #expect(backend.tastes.first?.ids == ["s1", "s2", "s3", "s4", "c2"])
        #expect(backend.tastes.first?.lean == [.women])
        #expect(backend.updates.map(\.step) == [.friends])
        #expect(log.events.map(\.0) == [.tasteSaved, .onboardingStepCompleted])
    }

    @Test func noLeanSavesNil() async {
        let model = await loadedModel()
        Self.styles.prefix(4).forEach(model.toggle)
        model.toggle(Self.categories[0])
        #expect(await model.save())
        #expect(backend.tastes.count == 1)
        #expect(backend.tastes.first?.lean == nil)
    }

    @Test func aFailedSaveStaysWithARedInlineError() async {
        backend.saveTasteResult = .failure(BackendFailure())
        let model = await loadedModel()
        Self.styles.prefix(4).forEach(model.toggle)
        model.toggle(Self.categories[0])
        #expect(await model.save() == false)
        #expect(model.saveError == PickTasteModel.saveFailedMessage)
        #expect(backend.updates.isEmpty)
    }
}

@MainActor
struct AddFriendsModelTests {
    @Test func skippingFinishesOnboarding() async {
        let backend = FakeAccountBackend()
        let log = EventLog()
        let model = AddFriendsModel(backend: backend, capture: log.capture)
        #expect(await model.skip())
        #expect(backend.updates.map(\.step) == [.done])
        #expect(log.events.map(\.1) == [["step": "friends"]])
    }

    @Test func aFailedSkipShowsARedInlineError() async {
        let backend = FakeAccountBackend()
        backend.updateResult = .failure(BackendFailure())
        let model = AddFriendsModel(backend: backend, capture: { _, _ in })
        #expect(await model.skip() == false)
        #expect(model.saveError == AddFriendsModel.saveFailedMessage)
    }
}

struct ProfileAvatarTests {
    @Test func buildsPhotoURLsLikeProductPhotos() throws {
        let base = try #require(URL(string: "https://img.example.com"))
        let url = ProfileAvatar.url(photoKey: "u/1/abc", width: .medium, base: base)
        #expect(url?.absoluteString == "https://img.example.com/u/1/abc/240.webp")
    }

    @Test func noCDNMeansNoURL() {
        #expect(ProfileAvatar.url(photoKey: "u/1/abc", width: .small, base: nil) == nil)
    }
}
