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
    }

    /// Where the photo upload is.
    enum PhotoState: Equatable {
        case none
        case uploading(UIImage)
        case uploaded(UIImage, key: String)
        case failed
    }

    /// The longest name the API accepts.
    static let nameLimit = 50
    /// The longest pronouns the API accepts.
    static let pronounsLimit = 30
    /// How long typing must pause before the username is checked.
    static let checkDelay: Duration = .milliseconds(350)
    /// Copy when the profile can't load.
    static let loadFailedMessage = "Couldn't load your profile. Try again."
    /// Red inline copy when saving fails.
    static let saveFailedMessage = "Couldn't save your profile. Try again."
    /// Red inline copy when the photo can't be read or uploaded.
    static let photoFailedMessage = "Couldn't upload that photo. Try another."

    var name = ""
    var username = ""
    var pronouns = ""

    private(set) var isLoading = true
    private(set) var loadFailed = false
    private(set) var usernameStatus: UsernameStatus = .empty
    private(set) var photo: PhotoState = .none
    private(set) var isSaving = false
    private(set) var saveError: String?

    @ObservationIgnored private let backend: any AccountBackend
    @ObservationIgnored private let capture: @MainActor (AnalyticsEvent, [String: String]) -> Void
    @ObservationIgnored private var hadProfile = false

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
    var normalizedUsername: String {
        var value = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") { value.removeFirst() }
        return value.lowercased()
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var trimmedPronouns: String { pronouns.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Continue is enabled: a name, an available username, no upload running and nothing saving.
    var canContinue: Bool {
        guard !isSaving, !trimmedName.isEmpty, trimmedName.count <= Self.nameLimit,
              trimmedPronouns.count <= Self.pronounsLimit, usernameStatus == .available
        else { return false }
        if case .uploading = photo { return false }
        return true
    }

    /// Whether a username follows the rules: 3–20 characters from `a–z 0–9 . _`.
    ///
    /// - Parameter username: A normalized username.
    static func followsRules(_ username: String) -> Bool {
        (3...20).contains(username.count) && username.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "_") }
    }

    /// Prefills the name, and the username and pronouns when resuming.
    func load() async {
        isLoading = true
        loadFailed = false
        do {
            let profile = try await backend.profile()
            hadProfile = profile.username != nil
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
    /// Call on every edit, then ``checkUsername()`` after ``checkDelay``.
    func usernameChanged() {
        let value = normalizedUsername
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
            status = switch try await backend.usernameAvailability(value) {
            case .available: .available
            case .taken(let suggestions): .taken(suggestions: suggestions)
            case .invalid: .invalid
            case .rateLimited: .rateLimited
            }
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

    /// Shrinks a picked photo to a JPEG and uploads it.
    ///
    /// - Parameter data: The picked photo's data, in any format UIKit reads, or `nil` when it couldn't be read.
    func pickPhoto(_ data: Data?) async {
        guard let data, let image = UIImage(data: data), let jpeg = Self.jpeg(from: image) else {
            photo = .failed
            return
        }
        photo = .uploading(image)
        do {
            let key = try await backend.uploadPhoto(jpeg)
            guard case .uploading(let current) = photo, current === image else { return }
            photo = .uploaded(image, key: key)
        } catch {
            guard case .uploading(let current) = photo, current === image else { return }
            photo = .failed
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
        do {
            switch try await backend.setUsername(normalizedUsername, name: trimmedName) {
            case .saved:
                break
            case .taken(let suggestions):
                usernameStatus = .taken(suggestions: suggestions)
                return false
            case .invalid:
                usernameStatus = .invalid
                return false
            }
            var photoKey: String?
            if case .uploaded(_, let key) = photo { photoKey = key }
            try await backend.updateProfile(
                name: trimmedName,
                pronouns: trimmedPronouns.isEmpty ? nil : trimmedPronouns,
                photoKey: photoKey,
                onboardingStep: .taste
            )
        } catch {
            if !Task.isCancelled { saveError = Self.saveFailedMessage }
            return false
        }
        if !hadProfile { capture(.signedUp, [:]) }
        hadProfile = true
        capture(.onboardingStepCompleted, ["step": "profile"])
        return true
    }

    private static func jpeg(from image: UIImage) -> Data? {
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 1080 / max(longest, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return resized.jpegData(compressionQuality: 0.85)
    }
}
