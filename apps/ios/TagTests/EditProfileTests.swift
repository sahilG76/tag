import Foundation
import Testing
import UIKit

@testable import Tag

private struct SaveFailure: Error {}

@MainActor
struct EditProfileModelTests {
    private let backend = FakeAccountBackend()
    private let account: AccountStore

    init() {
        account = AccountStore(backend: backend)
        account.show(AccountProfile(name: "ava stone", username: "ava", pronouns: "she/her", photoKey: "u/1/old"))
    }

    private static var photo: UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    private func setUsername(_ username: String, on model: EditProfileModel) async {
        model.fields.username = username
        model.usernameChanged()
        await model.checkUsername()
    }

    @Test func startsFromTheSavedProfileWithNothingToSave() {
        let model = EditProfileModel(account: account)
        #expect(model.fields.name == "ava stone")
        #expect(model.fields.username == "ava")
        #expect(model.fields.pronouns == "she/her")
        #expect(model.fields.photo?.key == "u/1/old")
        #expect(!model.hasChanges)
        #expect(!model.canSave)
    }

    @Test func savesOnlyWhatChangedAndShowsItEverywhere() async {
        let model = EditProfileModel(account: account)
        model.fields.name = "aVA o'Stone "
        #expect(await model.save())
        #expect(backend.usernamesSet.isEmpty)
        #expect(backend.updates == [ProfilePatch(name: .set("aVA o'Stone"))])
        #expect(account.profile == AccountProfile(name: "aVA o'Stone", username: "ava", pronouns: "she/her", photoKey: "u/1/old"))
    }

    @Test func spacesAroundANameAreNotAChange() {
        let model = EditProfileModel(account: account)
        model.fields.name = " ava stone "
        #expect(!model.hasChanges)
    }

    @Test(arguments: ["", "   ", String(repeating: "a", count: 51)])
    func aNameTheAPIRefusesCannotBeSaved(_ name: String) {
        let model = EditProfileModel(account: account)
        model.fields.name = name
        #expect(model.hasChanges)
        #expect(!model.canSave)
    }

    @Test func clearingPronounsSendsAClear() async {
        let model = EditProfileModel(account: account)
        model.fields.pronouns = ""
        #expect(await model.save())
        #expect(backend.updates == [ProfilePatch(pronouns: .clear)])
        #expect(account.profile?.pronouns == nil)
    }

    @Test func aNewUsernameIsCheckedThenSaved() async {
        let model = EditProfileModel(account: account)
        model.fields.username = "ava.s"
        model.usernameChanged()
        #expect(model.usernameStatus == .checking)
        #expect(!model.canSave)
        await model.checkUsername()
        #expect(model.canSave)
        #expect(await model.save())
        #expect(backend.usernamesSet.map(\.username) == ["ava.s"])
        #expect(backend.updates.isEmpty)
        #expect(account.profile?.username == "ava.s")
    }

    @Test func goingBackToYourOwnUsernameNeedsNoCheck() async {
        backend.availability["ben"] = .taken(suggestions: ["ben1"])
        let model = EditProfileModel(account: account)
        await setUsername("ben", on: model)
        #expect(model.usernameStatus == .taken(suggestions: ["ben1"]))
        #expect(!model.canSave)
        await setUsername("@AVA", on: model)
        #expect(model.usernameStatus == .empty)
        #expect(backend.checked == ["ben"])
        #expect(!model.hasChanges)
    }

    @Test func aUsernameTakenWhileSavingSavesNothing() async {
        backend.setUsernameResult = .success(.taken(suggestions: ["ava1"]))
        let model = EditProfileModel(account: account)
        model.fields.name = "ava s"
        await setUsername("ava.s", on: model)
        #expect(await model.save() == false)
        #expect(model.usernameStatus == .taken(suggestions: ["ava1"]))
        #expect(backend.updates.isEmpty)
        #expect(account.profile?.name == "ava stone")
        #expect(model.fields.name == "ava s")
    }

    @Test(arguments: ["", "  ", "@"])
    func clearingTheUsernameSaysWhySaveIsOff(_ username: String) async {
        let model = EditProfileModel(account: account)
        await setUsername(username, on: model)
        #expect(model.usernameStatus == .missing)
        #expect(model.usernameStatus.isRefusal)
        #expect(!model.canSave)
        #expect(backend.checked.isEmpty)
        await setUsername("av", on: model)
        #expect(model.usernameStatus == .invalid)
        await setUsername("ava", on: model)
        #expect(model.usernameStatus == .empty)
    }

    @Test func aFailedSaveKeepsWhatWasTyped() async {
        backend.updateResult = .failure(SaveFailure())
        let model = EditProfileModel(account: account)
        model.fields.name = "ava s"
        #expect(await model.save() == false)
        #expect(model.saveError == MakeProfileModel.saveFailedMessage)
        #expect(model.fields.name == "ava s")
        #expect(account.profile?.name == "ava stone")
        #expect(model.canSave)
        model.fields.name = "ava st"
        #expect(model.saveError == nil)
    }

    @Test func retryingAfterOnlyTheUsernameSavedSendsOnlyTheRest() async {
        backend.updateResult = .failure(SaveFailure())
        let model = EditProfileModel(account: account)
        model.fields.name = "ava s"
        await setUsername("ava.s", on: model)
        #expect(await model.save() == false)
        #expect(account.profile == AccountProfile(name: "ava stone", username: "ava.s", pronouns: "she/her", photoKey: "u/1/old"))
        #expect(model.canSave)
        backend.updateResult = .success(())
        #expect(await model.save())
        #expect(backend.usernamesSet.count == 1)
        #expect(account.profile?.name == "ava s")
        #expect(account.profile?.username == "ava.s")
    }

    @Test func aPickedPhotoUploadsThenSaves() async {
        let model = EditProfileModel(account: account)
        backend.whileUploading = {
            #expect(model.uploadingPhoto != nil)
            #expect(model.hasChanges)
            #expect(!model.canSave)
        }
        await model.pickPhoto(Self.photo)
        #expect(model.uploadingPhoto == nil)
        #expect(await model.save())
        #expect(backend.updates == [ProfilePatch(photoKey: .set("u/1/abc"))])
        #expect(account.profile?.photoKey == "u/1/abc")
    }

    @Test func aFailedUploadKeepsTheEarlierPhoto() async {
        backend.uploadResult = .failure(SaveFailure())
        let model = EditProfileModel(account: account)
        await model.pickPhoto(Self.photo)
        #expect(model.photoFailure == .uploadFailed)
        #expect(model.photoFailure?.message == "Couldn't upload your photo. Try again.")
        #expect(model.fields.photo?.key == "u/1/old")
        #expect(!model.hasChanges)
    }

    @Test func anUnreadablePhotoKeepsTheEarlierPhoto() async {
        let model = EditProfileModel(account: account)
        model.photoUnreadable()
        #expect(model.photoFailure == .unreadable)
        #expect(model.photoFailure?.message == "Couldn't read that photo. Try another.")
        #expect(model.fields.photo?.key == "u/1/old")
    }

    @Test func removingThePhotoClearsIt() async {
        let model = EditProfileModel(account: account)
        model.removePhoto()
        #expect(!model.hasPhoto)
        #expect(await model.save())
        #expect(backend.updates == [ProfilePatch(photoKey: .clear)])
        #expect(account.profile?.photoKey == nil)
    }

    @Test func removingAPhotoWhileItUploadsDropsIt() async {
        let model = EditProfileModel(account: account)
        backend.whileUploading = { model.removePhoto() }
        await model.pickPhoto(Self.photo)
        #expect(model.fields.photo == nil)
        #expect(model.photoFailure == nil)
    }
}

@MainActor
struct AccountStoreTests {
    private let backend = FakeAccountBackend()

    @Test func aFailedLoadKeepsTheProfile() async {
        let account = AccountStore(backend: backend)
        await account.load()
        backend.profileResult = .failure(SaveFailure())
        await account.load()
        #expect(account.profile?.name == "Alex Rivera")
    }

    @Test func theLastKnownProfileShowsWhenLoadingFailsAndLoadingAgainUpdatesIt() async throws {
        let name = "AccountStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        await AccountStore(backend: backend, accountID: "A", defaults: defaults).load()

        backend.profileResult = .failure(SaveFailure())
        let reopened = AccountStore(backend: backend, accountID: "a", defaults: defaults)
        await reopened.load()
        #expect(reopened.profile?.name == "Alex Rivera")
        #expect(!reopened.isCurrent)

        backend.profileResult = .success(AccountProfile(name: "ava", username: "ava", pronouns: nil, photoKey: "u/1/new"))
        await reopened.load()
        #expect(reopened.profile?.photoKey == "u/1/new")
        #expect(reopened.isCurrent)

        #expect(AccountStore(backend: backend, accountID: "b", defaults: defaults).profile == nil)
        defaults.set("kept", forKey: "viewed.recent.a")
        AccountStore.forgetAll(defaults: defaults)
        #expect(AccountStore(backend: backend, accountID: "a", defaults: defaults).profile == nil)
        #expect(defaults.string(forKey: "viewed.recent.a") == "kept")
    }

    @Test func anAnswerAfterSignOutIsNotStored() async throws {
        let name = "AccountStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var isSignedIn = true
        let account = AccountStore(backend: backend, accountID: "a", defaults: defaults, isSignedIn: { isSignedIn })
        backend.whileLoadingProfile = {
            isSignedIn = false
            AccountStore.forgetAll(defaults: defaults)
        }
        await account.load()
        #expect(AccountStore(backend: backend, accountID: "a", defaults: defaults).profile == nil)
    }

    @Test func anAnswerFromBeforeAnEditIsDropped() async {
        let account = AccountStore(backend: backend)
        let edited = AccountProfile(name: "ava", username: "ava", pronouns: nil, photoKey: nil)
        backend.whileLoadingProfile = { account.show(edited) }
        await account.load()
        #expect(account.profile == edited)
    }
}
