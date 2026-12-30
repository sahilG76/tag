import Observation
import UIKit

/// Edit profile: the fields as typed next to the saved ones, the live username check, the photo upload and the save.
@MainActor
@Observable
final class EditProfileModel {
    /// A profile photo in the images bucket. One picked here also has its image, to show before the CDN has it.
    struct Photo: Equatable {
        let key: String
        var image: UIImage?

        static func == (lhs: Photo, rhs: Photo) -> Bool { lhs.key == rhs.key }
    }

    /// Everything the screen edits.
    struct Fields: Equatable {
        var name: String
        var username: String
        var pronouns: String
        var photo: Photo?

        /// The fields as they are saved: trimmed, and the username as the API checks it.
        fileprivate var normalized: Fields {
            Fields(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                username: MakeProfileModel.normalized(username),
                pronouns: pronouns.trimmingCharacters(in: .whitespacesAndNewlines),
                photo: photo
            )
        }
    }

    /// The fields exactly as typed.
    var fields: Fields {
        didSet { if fields != oldValue { saveError = nil } }
    }

    private(set) var usernameStatus: MakeProfileModel.UsernameStatus = .empty
    /// A picked photo still uploading.
    private(set) var uploadingPhoto: UIImage?
    /// Why the last pick failed, or `nil` when it didn't.
    private(set) var photoFailure: MakeProfileModel.PhotoFailure?
    private(set) var isSaving = false
    private(set) var saveError: String?
    private var saved: Fields

    @ObservationIgnored private let account: AccountStore

    /// - Parameter account: The profile to edit, which shows what is saved here.
    init(account: AccountStore) {
        self.account = account
        let profile = account.profile
        let current = Fields(
            name: profile?.name ?? "",
            username: profile?.username ?? "",
            pronouns: profile?.pronouns ?? "",
            photo: profile?.photoKey.map { Photo(key: $0) }
        )
        saved = current
        fields = current
    }

    /// Leaving now would lose something.
    var hasChanges: Bool { fields.normalized != saved.normalized || uploadingPhoto != nil }

    var normalizedUsername: String { fields.normalized.username }

    var nameTooLong: Bool { fields.normalized.name.utf16.count > MakeProfileModel.nameLimit }

    var pronounsTooLong: Bool { fields.normalized.pronouns.utf16.count > MakeProfileModel.pronounsLimit }

    /// The circle shows a photo: one uploading, picked or saved.
    var hasPhoto: Bool { uploadingPhoto != nil || fields.photo != nil }

    /// Save is enabled: something changed, every field is one the API accepts, and nothing is uploading or saving.
    var canSave: Bool {
        hasChanges && !isSaving && uploadingPhoto == nil && !fields.normalized.name.isEmpty && !nameTooLong && !pronounsTooLong
            && (normalizedUsername == saved.username || usernameStatus == .available)
    }

    /// Marks the username as being checked, or answers at once when it is missing, breaks the rules or is already yours.
    /// Call on every edit, then ``checkUsername()`` after ``MakeProfileModel/checkDelay``.
    func usernameChanged() {
        let value = normalizedUsername
        if value == saved.username {
            usernameStatus = .empty
        } else if value.isEmpty {
            usernameStatus = .missing
        } else {
            usernameStatus = MakeProfileModel.followsRules(value) ? .checking : .invalid
        }
    }

    /// Asks the API whether the current username is free. An answer for a username edited since is dropped.
    func checkUsername() async {
        guard usernameStatus == .checking else { return }
        let value = normalizedUsername
        let status: MakeProfileModel.UsernameStatus
        do {
            status = .init(try await account.backend.usernameAvailability(value))
        } catch {
            guard !Task.isCancelled else { return }
            status = .checkFailed
        }
        guard value == normalizedUsername, !Task.isCancelled else { return }
        usernameStatus = status
    }

    /// Says the picked file isn't a photo the app can read. The photo shown before stays.
    func photoUnreadable() { photoFailure = .unreadable }

    /// Uploads the square chosen in Move and Scale. If it fails, the photo shown before stays.
    ///
    /// - Parameter image: The square, from ``PhotoCrop/cut(_:from:)``.
    func pickPhoto(_ image: UIImage) async {
        photoFailure = nil
        guard let jpeg = MakeProfileModel.jpeg(from: image) else {
            photoFailure = .unreadable
            return
        }
        uploadingPhoto = image
        let key = try? await account.backend.uploadPhoto(jpeg)
        guard uploadingPhoto === image else { return }
        uploadingPhoto = nil
        if let key {
            fields.photo = Photo(key: key, image: image)
        } else {
            photoFailure = .uploadFailed
        }
    }

    /// Takes the photo off, along with one still uploading.
    func removePhoto() {
        uploadingPhoto = nil
        photoFailure = nil
        fields.photo = nil
    }

    /// Saves what changed, the username first because it alone can be refused. Whatever was saved shows everywhere at
    /// once, and a failure keeps everything as typed.
    ///
    /// - Returns: `true` when all of it is saved; otherwise the screen shows why.
    func save() async -> Bool {
        guard canSave else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        let wanted = fields.normalized
        do {
            if wanted.username != saved.username {
                switch try await account.backend.setUsername(wanted.username, name: wanted.name) {
                case .saved:
                    saved.username = wanted.username
                    usernameStatus = .empty
                    showSaved()
                case .taken(let suggestions):
                    usernameStatus = .taken(suggestions: suggestions)
                    return false
                case .invalid:
                    usernameStatus = .invalid
                    return false
                }
            }
            let patch = patch(to: wanted)
            if patch != ProfilePatch() {
                try await account.backend.updateProfile(patch)
                saved = wanted
                showSaved()
            }
        } catch {
            saveError = MakeProfileModel.saveFailedMessage
            return false
        }
        return true
    }

    private func patch(to wanted: Fields) -> ProfilePatch {
        let current = saved.normalized
        var patch = ProfilePatch()
        if wanted.name != current.name { patch.name = .set(wanted.name) }
        if wanted.pronouns != current.pronouns { patch.pronouns = wanted.pronouns.isEmpty ? .clear : .set(wanted.pronouns) }
        if wanted.photo != current.photo { patch.photoKey = wanted.photo.map { .set($0.key) } ?? .clear }
        return patch
    }

    private func showSaved() {
        if let photo = saved.photo, let image = photo.image { ProfileAvatar.remember(image, photoKey: photo.key) }
        account.show(AccountProfile(
            name: saved.name,
            username: saved.username,
            pronouns: saved.pronouns.isEmpty ? nil : saved.pronouns,
            photoKey: saved.photo?.key
        ))
    }
}
