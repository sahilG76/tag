import Observation
import UIKit

/// How a screen opens profile and taste editing.
struct ProfileEditing {
    /// Where Edit profile opens from.
    enum Entry {
        /// Your photo and name at the top of Profile.
        case profile
        /// A row in Settings.
        case settings
    }

    let entry: Entry
    let editProfile: () -> Void
    let editTaste: () -> Void
}

/// Edit profile: the fields as typed next to the saved ones, the username check and the save.
@MainActor
@Observable
final class EditProfileModel {
    /// The photo the profile would have after saving.
    enum Photo: Equatable {
        case none
        case saved(key: String)
        case picked(UIImage)
    }

    /// Everything the screen edits, exactly as typed.
    struct Fields: Equatable {
        var name: String
        var username: String
        var pronouns: String
        var photo: Photo
    }

    let saved: Fields
    var fields: Fields
    var usernameStatus: MakeProfileModel.UsernameStatus
    var choosingPhotoAction = false
    var confirmingDiscard = false
    private(set) var isSaving: Bool
    private(set) var saveError: String?

    @ObservationIgnored private let check: (String) async -> MakeProfileModel.UsernameStatus
    @ObservationIgnored private let commit: (Fields) async -> Bool

    /// - Parameters:
    ///   - saved: The profile as it is now.
    ///   - fields: The fields to start from; the saved ones by default.
    ///   - usernameStatus: What the line under the username says first.
    ///   - isSaving: Whether a save is running.
    ///   - saveError: Why the last save failed.
    ///   - check: Asks whether a normalized username is free.
    ///   - commit: Saves the fields and returns whether that worked.
    init(
        saved: Fields,
        fields: Fields? = nil,
        usernameStatus: MakeProfileModel.UsernameStatus = .empty,
        isSaving: Bool = false,
        saveError: String? = nil,
        check: @escaping (String) async -> MakeProfileModel.UsernameStatus,
        commit: @escaping (Fields) async -> Bool
    ) {
        self.saved = saved
        self.fields = fields ?? saved
        self.usernameStatus = usernameStatus
        self.isSaving = isSaving
        self.saveError = saveError
        self.check = check
        self.commit = commit
    }

    var hasChanges: Bool { fields != saved }

    var normalizedUsername: String { MakeProfileModel.normalized(fields.username) }

    var nameTooLong: Bool { Self.trimmed(fields.name).utf16.count > MakeProfileModel.nameLimit }

    var pronounsTooLong: Bool { Self.trimmed(fields.pronouns).utf16.count > MakeProfileModel.pronounsLimit }

    private var usernameIsFine: Bool {
        normalizedUsername == saved.username || usernameStatus == .available
    }

    /// Save is enabled: something changed, every field is one the API accepts and nothing is saving.
    var canSave: Bool {
        hasChanges && !isSaving && !Self.trimmed(fields.name).isEmpty && !nameTooLong && !pronounsTooLong && usernameIsFine
    }

    /// Checks the username after an edit. Your own username needs no check and shows no line.
    func usernameChanged() async {
        let value = normalizedUsername
        guard value != saved.username else {
            usernameStatus = .empty
            return
        }
        guard MakeProfileModel.followsRules(value) else {
            usernameStatus = value.isEmpty ? .empty : .invalid
            return
        }
        usernameStatus = .checking
        try? await Task.sleep(for: MakeProfileModel.checkDelay)
        guard !Task.isCancelled else { return }
        let status = await check(value)
        guard !Task.isCancelled, value == normalizedUsername else { return }
        usernameStatus = status
    }

    /// Saves the fields. A failure keeps everything as typed.
    ///
    /// - Returns: `true` when saved; otherwise the screen shows why.
    func save() async -> Bool {
        guard canSave else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        guard await commit(fields) else {
            saveError = MakeProfileModel.saveFailedMessage
            return false
        }
        return true
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
