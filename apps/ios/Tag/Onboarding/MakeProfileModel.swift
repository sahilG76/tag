import Foundation
import Observation
import UIKit

/// Make your profile: name, username with a live check, optional photo and pronouns.
@MainActor
@Observable
final class MakeProfileModel {
    /// What the line under the username field says.
    enum UsernameStatus: Equatable {
        case empty
        case checking
        case available
        case taken(suggestions: [String])
        case invalid
        case rateLimited
        case checkFailed

        /// The line says, in red, why the username can't be used yet.
        var isRefusal: Bool {
            switch self {
            case .empty, .checking, .available: false
            case .taken, .invalid, .rateLimited, .checkFailed: true
            }
        }

        /// What the line says for an answer from the live check.
        init(_ availability: UsernameAvailability) {
            self = switch availability {
            case .available: .available
            case .taken(let suggestions): .taken(suggestions: suggestions)
            case .invalid: .invalid
            case .rateLimited: .rateLimited
            }
        }
    }

    /// Why a picked photo wasn't uploaded.
    enum PhotoFailure: Equatable {
        /// The picked file isn't an image the app can read.
        case unreadable
        /// The API or the images bucket didn't take the upload, or the connection failed.
        case uploadFailed

        /// Red inline copy under the photo.
        var message: String {
            switch self {
            case .unreadable: "Couldn't read that photo. Try another."
            case .uploadFailed: "Couldn't upload your photo. Try again."
            }
        }
    }

    /// A photo uploaded to the images bucket, ready to save with the profile.
    struct UploadedPhoto: Equatable {
        let image: UIImage
        let key: String
    }

    /// The longest name the API accepts, in UTF-16 units like its schema counts.
    static let nameLimit = 50
    /// The longest pronouns the API accepts, in UTF-16 units like its schema counts.
    static let pronounsLimit = 30
    /// How long typing must pause before the username is checked.
    static let checkDelay: Duration = .milliseconds(350)
    /// Copy when the profile can't load.
    static let loadFailedMessage = "Couldn't load your profile. Try again."
    /// Red inline copy when saving fails.
    static let saveFailedMessage = "Couldn't save your profile. Try again."
    /// Red inline copy under a name that is too long.
    static let nameTooLongMessage = "Names can be up to \(nameLimit) characters."
    /// Red inline copy under pronouns that are too long.
    static let pronounsTooLongMessage = "Pronouns can be up to \(pronounsLimit) characters."

    var name = ""
    var username = ""
    var pronouns = ""

    private(set) var isLoading = true
    private(set) var loadFailed = false
    private(set) var usernameStatus: UsernameStatus = .empty
    /// The photo that saves with the profile. A failed later pick leaves it as it is.
    private(set) var photo: UploadedPhoto?
    /// The key of the photo already on the profile, when coming back to this step.
    private(set) var savedPhotoKey: String?
    /// A picked photo still uploading.
    private(set) var uploadingPhoto: UIImage?
    /// Why the last pick failed, or `nil` when it didn't.
    private(set) var photoFailure: PhotoFailure?
    private(set) var isSaving = false
    private(set) var saveError: String?

    @ObservationIgnored private let backend: any AccountBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent, [String: String]) -> Void
    @ObservationIgnored private var statusUsername = ""
    @ObservationIgnored private var savedPronouns: String?

    /// - Parameters:
    ///   - backend: The profile calls.
    ///   - capture: Sends an analytics event.
    init(
        backend: any AccountBackend,
        capture: @escaping @MainActor (AnalyticsEvent, [String: String]) -> Void = { Analytics.capture($0, properties: $1) }
    ) {
        self.backend = backend
        self.capture = capture
    }

    /// The username as the API checks it: trimmed, a leading `@` dropped, lowercased.
    var normalizedUsername: String { Self.normalized(username) }

    /// A username as the API checks it: trimmed, a leading `@` dropped, lowercased.
    ///
    /// - Parameter username: The username as typed.
    static func normalized(_ username: String) -> String {
        var value = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { value.removeFirst() }
        return value.lowercased()
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var trimmedPronouns: String { pronouns.trimmingCharacters(in: .whitespacesAndNewlines) }

    var nameTooLong: Bool { trimmedName.utf16.count > Self.nameLimit }

    var pronounsTooLong: Bool { trimmedPronouns.utf16.count > Self.pronounsLimit }

    /// The photo the circle shows: the one uploading, else the one uploaded.
    var shownPhoto: UIImage? { uploadingPhoto ?? photo?.image }

    /// The circle shows a photo: one uploading, uploaded or already on the profile.
    var hasPhoto: Bool { shownPhoto != nil || savedPhotoKey != nil }

    /// Continue is enabled: a name, an available username, lengths the API accepts, no upload running and nothing saving.
    var canContinue: Bool {
        !isSaving && !trimmedName.isEmpty && !nameTooLong && !pronounsTooLong
            && usernameStatus == .available && uploadingPhoto == nil
    }

    /// Whether a username follows the rules: 3–20 characters from `a–z 0–9 . _`.
    ///
    /// - Parameter username: A normalized username.
    static func followsRules(_ username: String) -> Bool {
        (3...20).contains(username.count) && username.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "_") }
    }

    /// Prefills the name, and the username, pronouns and photo when resuming.
    func load() async {
        isLoading = true
        loadFailed = false
        do {
            let profile = try await backend.profile()
            savedPronouns = profile.pronouns
            savedPhotoKey = profile.photoKey
            if name.isEmpty { name = profile.name }
            if username.isEmpty, let existing = profile.username { username = existing }
            if pronouns.isEmpty, let existing = profile.pronouns { pronouns = existing }
            isLoading = false
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
        }
    }

    /// Marks the username as being checked, or answers locally when it is empty or breaks the rules.
    /// Call on every edit, then ``checkUsername()`` after ``checkDelay``. An edit that leaves the normalized username
    /// as it was, such as a change of case, keeps the current status.
    func usernameChanged() {
        let value = normalizedUsername
        guard value != statusUsername else { return }
        statusUsername = value
        if value.isEmpty {
            usernameStatus = .empty
        } else if !Self.followsRules(value) {
            usernameStatus = .invalid
        } else {
            usernameStatus = .checking
        }
    }

    /// Asks the API whether the current username is free. An answer for a username edited since is dropped.
    func checkUsername() async {
        guard usernameStatus == .checking else { return }
        let value = normalizedUsername
        let status: UsernameStatus
        do {
            status = .init(try await backend.usernameAvailability(value))
        } catch {
            guard !Task.isCancelled else { return }
            status = .checkFailed
        }
        guard value == normalizedUsername, !Task.isCancelled else { return }
        usernameStatus = status
    }

    /// Fills in a suggested username and checks it.
    ///
    /// - Parameter suggestion: One of the suggestions shown under a taken username.
    func useSuggestion(_ suggestion: String) async {
        username = suggestion
        usernameChanged()
        await checkUsername()
    }

    /// Shrinks a picked photo to a JPEG and uploads it. If it fails, the photo uploaded before stays.
    ///
    /// - Parameter data: The picked photo's data, in any format UIKit reads, or `nil` when it couldn't be read.
    func pickPhoto(_ data: Data?) async {
        photoFailure = nil
        guard let data, let image = UIImage(data: data), let jpeg = Self.jpeg(from: image) else {
            photoFailure = .unreadable
            return
        }
        uploadingPhoto = image
        let key: String?
        do {
            key = try await backend.uploadPhoto(jpeg)
        } catch {
            key = nil
        }
        guard uploadingPhoto === image else { return }
        uploadingPhoto = nil
        if let key {
            photo = UploadedPhoto(image: image, key: key)
        } else {
            photoFailure = .uploadFailed
        }
    }

    /// Makes or updates the profile and moves onboarding on to Pick your taste.
    ///
    /// - Returns: `true` when saved; otherwise the screen shows why.
    func save() async -> Bool {
        guard canContinue else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        let madeProfile: Bool
        do {
            switch try await backend.setUsername(normalizedUsername, name: trimmedName) {
            case .saved(let made):
                madeProfile = made
            case .taken(let suggestions):
                usernameStatus = .taken(suggestions: suggestions)
                return false
            case .invalid:
                usernameStatus = .invalid
                return false
            }
            if madeProfile { capture(.signedUp, [:]) }
            try await backend.updateProfile(ProfilePatch(
                name: .set(trimmedName),
                pronouns: pronounsUpdate,
                photoKey: photo.map { .set($0.key) } ?? .keep,
                onboardingStep: .taste
            ))
        } catch {
            if !Task.isCancelled { saveError = Self.saveFailedMessage }
            return false
        }
        savedPronouns = trimmedPronouns.isEmpty ? nil : trimmedPronouns
        if let photo { ProfileAvatar.remember(photo.image, photoKey: photo.key) }
        capture(.onboardingStepCompleted, ["step": "profile"])
        return true
    }

    private var pronounsUpdate: FieldUpdate<String> {
        if !trimmedPronouns.isEmpty { return .set(trimmedPronouns) }
        return savedPronouns == nil ? .keep : .clear
    }

    /// Shrinks a photo to what profiles need: a JPEG at most 1080 px on its longest side.
    ///
    /// - Parameter image: The picked photo.
    static func jpeg(from image: UIImage) -> Data? {
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 1080 / max(longest, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return resized.jpegData(compressionQuality: 0.85)
    }
}
