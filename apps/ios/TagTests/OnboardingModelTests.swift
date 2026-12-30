import APIClient
import Foundation
import Testing
import UIKit

@testable import Tag

private struct BackendFailure: Error {}

@MainActor
final class FakeAccountBackend: AccountBackend {
    var profileResult: Result<AccountProfile, any Error> = .success(AccountProfile(name: "Alex Rivera", username: nil, pronouns: nil, photoKey: nil))
    var availability: [String: UsernameAvailability] = [:]
    var setUsernameResult: Result<UsernameUpdate, any Error> = .success(.saved(madeProfile: true))
    var updateResult: Result<Void, any Error> = .success(())
    var uploadResult: Result<String, any Error> = .success("u/1/abc")
    var labels: [TasteLabel] = []
    var savedTasteResult: Result<SavedTaste, any Error> = .success(SavedTaste(labelIDs: [], browseLean: nil))
    var saveTasteResult: Result<Void, any Error> = .success(())

    var whileChecking: (() -> Void)?
    var whileUploading: (() -> Void)?
    var whileLoadingProfile: (() -> Void)?
    var whileLoadingSavedTaste: (() async -> Void)?
    private(set) var checked: [String] = []
    private(set) var usernamesSet: [(username: String, name: String)] = []
    private(set) var updates: [ProfilePatch] = []
    private(set) var tastes: [(ids: [String], lean: [Department]?)] = []

    func profile() async throws -> AccountProfile {
        whileLoadingProfile?()
        return try profileResult.get()
    }

    func usernameAvailability(_ username: String) async throws -> UsernameAvailability {
        checked.append(username)
        whileChecking?()
        return availability[username] ?? .available
    }

    func setUsername(_ username: String, name: String) async throws -> UsernameUpdate {
        usernamesSet.append((username, name))
        return try setUsernameResult.get()
    }

    func updateProfile(_ patch: ProfilePatch) async throws {
        updates.append(patch)
        try updateResult.get()
    }

    func uploadPhoto(_ jpeg: Data) async throws -> String {
        whileUploading?()
        return try uploadResult.get()
    }

    func savedTaste() async throws -> SavedTaste {
        await whileLoadingSavedTaste?()
        return try savedTasteResult.get()
    }

    func onboardingLabels() async throws -> [TasteLabel] { labels }

    func saveTaste(labelIDs: [String], browseLean: [Department]?) async throws {
        tastes.append((labelIDs, browseLean))
        try saveTasteResult.get()
    }
}

@MainActor
final class EventLog {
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

    @Test func namesOnlyTheSignInThatIsOffered() {
        #expect(MakeProfileModel.nameFootnote.contains("Google"))
        #expect(!MakeProfileModel.nameFootnote.contains("Apple"))
    }

    @Test func resumingPrefillsTheSavedUsernameAndPronouns() async {
        backend.profileResult = .success(AccountProfile(name: "Alex", username: "alex", pronouns: "they/them", photoKey: nil))
        let model = makeModel()
        await model.load()
        #expect(model.username == "alex")
        #expect(model.pronouns == "they/them")
    }

    @Test func resumingShowsTheSavedPhotoAndKeepsIt() async {
        backend.profileResult = .success(AccountProfile(name: "Alex", username: "alex", pronouns: nil, photoKey: "u/1/old"))
        let model = makeModel()
        #expect(!model.hasPhoto)
        await model.load()
        #expect(model.hasPhoto)
        #expect(model.savedPhotoKey == "u/1/old")
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.updates.first?.photoKey == .keep)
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
        #expect(backend.updates == [ProfilePatch(name: .set("Alex"), pronouns: .set("they/them"), photoKey: .keep, onboardingStep: .taste)])
        #expect(log.events.map(\.0) == [.signedUp, .onboardingStepCompleted])
    }

    @Test func savingWithoutPronounsLeavesThemOut() async {
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.updates.first?.pronouns == .keep)
    }

    @Test func clearingSavedPronounsSendsAClear() async {
        backend.profileResult = .success(AccountProfile(name: "Alex", username: "alex", pronouns: "she/her", photoKey: nil))
        let model = makeModel()
        await model.load()
        model.usernameChanged()
        await model.checkUsername()
        model.pronouns = "  "
        #expect(await model.save())
        #expect(backend.updates.first?.pronouns == .clear)
    }

    @Test func pronounsClearedAfterAnEarlierSaveAreClearedToo() async {
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.pronouns = "they/them"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        model.pronouns = ""
        #expect(await model.save())
        #expect(backend.updates.map(\.pronouns) == [.set("they/them"), .clear])
    }

    @Test func changingAnExistingProfileDoesNotCountAsASignUp() async {
        backend.setUsernameResult = .success(.saved(madeProfile: false))
        let model = makeModel()
        await model.load()
        model.username = "alex"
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
        #expect(log.events.map(\.0) == [.signedUp])
    }

    @Test func anUploadedPhotoIsSavedWithTheProfile() async {
        let model = makeModel()
        await model.load()
        await model.pickPhoto(Self.photo)
        #expect(model.photo?.key == "u/1/abc")
        #expect(model.uploadingPhoto == nil)
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(await model.save())
        #expect(backend.updates.first?.photoKey == .set("u/1/abc"))
    }

    @Test func anUnreadablePhotoFails() async {
        let model = makeModel()
        model.photoUnreadable()
        #expect(model.photoFailure == .unreadable)
        #expect(model.photoFailure?.message == "Couldn't read that photo. Try another.")
        #expect(model.photo == nil)
    }

    @Test func aFailedUploadFails() async {
        backend.uploadResult = .failure(AccountError.photoUploadFailed)
        let model = makeModel()
        await model.pickPhoto(Self.photo)
        #expect(model.photoFailure == .uploadFailed)
        #expect(model.photoFailure?.message == "Couldn't upload your photo. Try again.")
        #expect(model.photo == nil)
        #expect(model.uploadingPhoto == nil)
    }

    @Test func aFailedNewPickKeepsTheEarlierPhoto() async {
        let model = makeModel()
        await model.pickPhoto(Self.photo)
        backend.uploadResult = .failure(AccountError.photoUploadFailed)
        await model.pickPhoto(Self.photo)
        #expect(model.photoFailure == .uploadFailed)
        #expect(model.photo?.key == "u/1/abc")
        #expect(model.shownPhoto != nil)
        model.photoUnreadable()
        #expect(model.photo?.key == "u/1/abc")
    }

    @Test func aCaseOnlyEditKeepsTheUsernameStatus() async {
        let model = makeModel()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        #expect(model.usernameStatus == .available)
        model.username = "Alex"
        model.usernameChanged()
        #expect(model.usernameStatus == .available)
        #expect(backend.checked == ["alex"])
    }

    @Test func countsLengthsInUTF16LikeTheAPI() async {
        let model = makeModel()
        await model.load()
        model.username = "alex"
        model.usernameChanged()
        await model.checkUsername()
        model.name = String(repeating: "😀", count: 25)
        #expect(!model.nameTooLong)
        model.name = String(repeating: "😀", count: 26)
        #expect(model.nameTooLong)
        #expect(!model.canContinue)
        model.name = "Alex"
        model.pronouns = String(repeating: "é", count: 30)
        #expect(!model.pronounsTooLong)
        model.pronouns = String(repeating: "👋🏽", count: 8)
        #expect(model.pronounsTooLong)
        #expect(!model.canContinue)
    }

    @Test func aFailedLoadOffersRetry() async {
        backend.profileResult = .failure(BackendFailure())
        let model = makeModel()
        await model.load()
        #expect(model.loadFailed)
    }

    private static var photo: UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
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
        #expect(backend.updates.map(\.onboardingStep) == [.friends])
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
struct SavedPicksInOnboardingTests {
    private let backend = FakeAccountBackend()

    private static let styles = (1...6).map { TasteLabel(id: "s\($0)", name: "Style \($0)", kind: .style) }
    private static let category = TasteLabel(id: "c1", name: "Category", kind: .category)

    private func newModel() -> PickTasteModel {
        backend.labels = Self.styles + [Self.category]
        return PickTasteModel(backend: backend, capture: { _, _ in })
    }

    @Test func comingBackShowsTheSavedPicks() async {
        backend.savedTasteResult = .success(SavedTaste(labelIDs: ["s1", "s2", "s3", "s4", "c1"], browseLean: [.women]))
        let model = newModel()
        await model.load()
        #expect(model.picked == ["s1", "s2", "s3", "s4", "c1"])
        #expect(model.browse == [.womenswear])
        #expect(model.counterText == "5 picked — nice.")
        #expect(model.canContinue)
    }

    @Test func aNewPersonStartsWithNothingPicked() async {
        let model = newModel()
        await model.load()
        #expect(model.picked.isEmpty)
        #expect(model.browse.isEmpty)
        #expect(model.loadError == nil)
    }

    @Test func savedPicksThatCannotLoadStillLetThemPick() async {
        backend.savedTasteResult = .failure(BackendFailure())
        let model = newModel()
        await model.load()
        #expect(!model.isLoading)
        #expect(model.loadError == nil)
        Self.styles.prefix(4).forEach(model.toggle)
        model.toggle(Self.category)
        #expect(await model.save())
    }

    @Test func picksCanBeMadeWhileTheSavedOnesLoad() async {
        backend.savedTasteResult = .success(SavedTaste(labelIDs: ["s1", "s2"], browseLean: [.women]))
        let model = newModel()
        backend.whileLoadingSavedTaste = {
            while model.isLoading { await Task.yield() }
            model.toggle(Self.styles[4])
            model.toggle(.menswear)
        }
        await model.load()
        #expect(model.picked == ["s1", "s2", "s5"])
        #expect(model.browse == [.menswear])
    }
}

@MainActor
struct YourStyleTests {
    private let backend = FakeAccountBackend()
    private let log = EventLog()

    private static let styles = (1...6).map { TasteLabel(id: "s\($0)", name: "Style \($0)", kind: .style) }
    private static let category = TasteLabel(id: "c1", name: "Category", kind: .category)

    private func loadedModel(picks: [String] = ["s1", "s2", "s3", "s4", "c1"], lean: [Department]? = [.women]) async -> PickTasteModel {
        backend.labels = Self.styles + [Self.category]
        backend.savedTasteResult = .success(SavedTaste(labelIDs: picks, browseLean: lean))
        let model = PickTasteModel(backend: backend, purpose: .editing, capture: log.capture)
        await model.load()
        return model
    }

    @Test func startsFromTheSavedPicksWithNothingToSave() async {
        let model = await loadedModel()
        #expect(model.picked == ["s1", "s2", "s3", "s4", "c1"])
        #expect(model.browse == [.womenswear])
        #expect(!model.hasChanges)
        #expect(!model.canContinue)
    }

    @Test func undoingAChangeLeavesNothingToSave() async {
        let model = await loadedModel()
        model.toggle(Self.styles[4])
        #expect(model.canContinue)
        model.toggle(Self.styles[4])
        #expect(!model.hasChanges)
    }

    @Test func droppingBelowFivePicksCannotBeSaved() async {
        let model = await loadedModel()
        model.toggle(Self.styles[0])
        #expect(model.hasChanges)
        #expect(!model.canContinue)
        #expect(model.counterText == "4 picked · 1 more to go")
    }

    @Test func noSavedLeanShowsAsEverything() async {
        let model = await loadedModel(lean: nil)
        #expect(model.browse == [.everything])
        #expect(!model.hasChanges)
    }

    @Test func changingOnlyTheLeanCanBeSaved() async {
        let model = await loadedModel()
        model.toggle(.everything)
        #expect(await model.save())
        #expect(backend.tastes.count == 1)
        #expect(backend.tastes.first?.lean == nil)
    }

    @Test func savingLeavesOnboardingAlone() async {
        let model = await loadedModel()
        model.toggle(Self.styles[4])
        #expect(await model.save())
        #expect(backend.tastes.first?.ids == ["s1", "s2", "s3", "s4", "s5", "c1"])
        #expect(backend.updates.isEmpty)
        #expect(log.events.map(\.0) == [.tasteSaved])
    }

    @Test func aFailedSaveKeepsThePicks() async {
        backend.saveTasteResult = .failure(BackendFailure())
        let model = await loadedModel()
        model.toggle(Self.styles[4])
        #expect(await model.save() == false)
        #expect(model.picked.contains("s5"))
        #expect(model.saveError == PickTasteModel.saveFailedMessage)
        #expect(model.canContinue)
    }

    @Test func savedPicksThatCannotLoadOfferRetry() async {
        backend.savedTasteResult = .failure(BackendFailure())
        let model = PickTasteModel(backend: backend, purpose: .editing, capture: log.capture)
        await model.load()
        #expect(model.loadError == PickTasteModel.loadFailedMessage)
    }
}

@MainActor
struct AddFriendsModelTests {
    @Test func continuingFinishesOnboarding() async {
        let backend = FakeAccountBackend()
        let log = EventLog()
        let model = AddFriendsModel(backend: backend, capture: log.capture)
        #expect(await model.finish())
        #expect(backend.updates.map(\.onboardingStep) == [.done])
        #expect(log.events.map(\.1) == [["step": "friends"]])
    }

    @Test func theNewestErrorShows() async {
        let backend = FakeAccountBackend()
        backend.updateResult = .failure(BackendFailure())
        let model = AddFriendsModel(backend: backend, capture: { _, _ in })
        #expect(await model.finish() == false)

        model.requestsChanged(.failure("Couldn't accept — try again"))
        #expect(model.error == "Couldn't accept — try again")

        #expect(await model.finish() == false)
        #expect(model.error == AddFriendsModel.saveFailedMessage)

        model.requestsChanged(nil)
        #expect(model.error == nil)
        model.requestsChanged(.success("You and Maya are friends"))
        #expect(model.error == nil)
    }

    @Test func aFailedContinueShowsARedInlineError() async {
        let backend = FakeAccountBackend()
        backend.updateResult = .failure(BackendFailure())
        let model = AddFriendsModel(backend: backend, capture: { _, _ in })
        #expect(await model.finish() == false)
        #expect(model.error == AddFriendsModel.saveFailedMessage)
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

    @Test func photoRequestsSkipTheLocalHTTPCacheSoAnEarly404DoesNotStick() throws {
        let base = try #require(URL(string: "https://img.example.com"))
        let request = try #require(ProfileAvatar.imageRequest(photoKey: "u/1/abc", width: .medium, base: base))
        #expect(request.url?.absoluteString == "https://img.example.com/u/1/abc/240.webp")
        #expect(request.urlRequest?.cachePolicy == .reloadIgnoringLocalCacheData)
    }
}

struct ProfilePatchTests {
    @Test func leavesOutKeptFieldsAndSendsNullToClear() throws {
        let patch = ProfilePatch(name: .set("Alex"), pronouns: .clear, photoKey: .keep, onboardingStep: .taste)
        let json = String(decoding: try patch.jsonData(), as: UTF8.self)
        #expect(json == #"{"name":"Alex","onboardingStep":"taste","pronouns":null}"#)
    }

    @Test func aStepOnlyPatchSendsOnlyTheStep() throws {
        let json = String(decoding: try ProfilePatch(onboardingStep: .done).jsonData(), as: UTF8.self)
        #expect(json == #"{"onboardingStep":"done"}"#)
    }
}

@MainActor
struct StorageErrorCodeTests {
    @Test func readsOnlyTheS3ErrorCode() {
        let body = Data("""
        <?xml version="1.0" encoding="UTF-8"?><Error><Code>SignatureDoesNotMatch</Code><Message>secret detail</Message></Error>
        """.utf8)
        #expect(APIAccountBackend.storageErrorCode(in: body) == "SignatureDoesNotMatch")
    }

    @Test(arguments: ["", "not xml", "<Code></Code>", "<Code>has space</Code>", "<Code>unterminated"])
    func ignoresAnythingElse(_ body: String) {
        #expect(APIAccountBackend.storageErrorCode(in: Data(body.utf8)) == nil)
    }
}

struct OnboardingScreenTests {
    @Test func countsOnlyTheScreensThatExist() {
        #expect(OnboardingScreen.allCases.map(\.counterText) == ["1 of 3", "2 of 3", "3 of 3"])
    }

    @Test(arguments: [
        (Components.Schemas.OnboardingStep.profile, "1 of 3"),
        (.phone, "2 of 3"),
        (.taste, "2 of 3"),
        (.friends, "3 of 3"),
    ])
    func countsEachStep(step: Components.Schemas.OnboardingStep, counter: String) {
        #expect(OnboardingScreen(step: step)?.counterText == counter)
    }

    @Test func showsPickYourTasteForThePhoneStep() {
        #expect(OnboardingScreen(step: .phone) == .pickTaste)
    }

    @Test func countsNothingOnceOnboardingIsDone() {
        #expect(OnboardingScreen(step: .done) == nil)
    }
}
