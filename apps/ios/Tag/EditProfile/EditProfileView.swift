import DesignTokens
import PhotosUI
import SwiftUI

/// Edit profile: your photo, name, username and pronouns, saved together. Cancel asks first when something changed.
struct EditProfileView: View {
    private static let usernameID = "username"

    @State private var model: EditProfileModel
    @State private var choosingPhotoAction = false
    @State private var confirmingDiscard = false
    @State private var pickingPhoto = false
    @State private var photoItem: PhotosPickerItem?
    private let close: (Bool) -> Void

    /// - Parameters:
    ///   - account: The profile to edit.
    ///   - close: Closes the sheet, told whether the profile was saved.
    init(account: AccountStore, close: @escaping (Bool) -> Void) {
        _model = State(initialValue: EditProfileModel(account: account))
        self.close = close
    }

    var body: some View {
        EditSheet(
            title: "Edit profile",
            hasChanges: model.hasChanges,
            canSave: model.canSave,
            isSaving: model.isSaving,
            saveError: model.saveError,
            confirmingDiscard: $confirmingDiscard,
            save: { Task { if await model.save() { close(true) } } },
            close: { close(false) }
        ) {
            form
        }
        .onChange(of: model.normalizedUsername) { model.usernameChanged() }
        .task(id: model.normalizedUsername) {
            try? await Task.sleep(for: MakeProfileModel.checkDelay)
            guard !Task.isCancelled else { return }
            await model.checkUsername()
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) {
            guard let item = photoItem else { return }
            photoItem = nil
            Task { await model.pickPhoto(try? await item.loadTransferable(type: Data.self)) }
        }
    }

    private var form: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                    photo
                    ProfileField("Name", error: model.nameTooLong ? MakeProfileModel.nameTooLongMessage : nil) {
                        TextField("", text: $model.fields.name, prompt: Text("Your name").foregroundStyle(Theme.colors.muted))
                            .textContentType(.name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    UsernameField(username: $model.fields.username, status: model.usernameStatus, handle: model.normalizedUsername, suggestionHeight: 44) {
                        model.fields.username = $0
                    }
                    .id(Self.usernameID)
                    ProfileField(
                        "Pronouns",
                        optional: true,
                        footnote: "Shown on your profile. Never used for what you see.",
                        error: model.pronounsTooLong ? MakeProfileModel.pronounsTooLongMessage : nil
                    ) {
                        TextField(
                            "",
                            text: $model.fields.pronouns,
                            prompt: Text("e.g. he/him, she/her, they/them").foregroundStyle(Theme.colors.muted)
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                }
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.vertical, Theme.Spacing.space4)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.usernameStatus) { _, status in
                guard status != .empty else { return }
                withAnimation { scroll.scrollTo(Self.usernameID, anchor: UnitPoint(x: 0.5, y: 0.95)) }
            }
        }
    }

    private var photo: some View {
        VStack(spacing: Theme.Spacing.space2) {
            Button {
                if model.hasPhoto { choosingPhotoAction = true } else { pickingPhoto = true }
            } label: {
                VStack(spacing: 10) {
                    photoCircle
                        .compositingGroup()
                        .overlay(alignment: .bottomTrailing) { EditBadge(size: 32).offset(x: 2, y: 2) }
                    Text(model.hasPhoto ? "Change photo" : "Add a photo")
                        .font(.custom(Theme.Typography.family, size: 13).weight(.bold))
                        .foregroundStyle(Theme.colors.text)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .confirmationDialog("Profile photo", isPresented: $choosingPhotoAction) {
                Button("Choose a new photo") { pickingPhoto = true }
                Button("Remove photo", role: .destructive) { model.removePhoto() }
            }
            if model.photoFailed { InlineError(message: MakeProfileModel.photoFailedMessage) }
        }
        .frame(maxWidth: .infinity)
    }

    private var photoCircle: some View {
        ZStack {
            if let image = model.uploadingPhoto ?? model.fields.photo?.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 96, height: 96)
                    .clipShape(Circle())
                    .contentShape(.circle)
            } else {
                ProfileAvatar(name: model.fields.name, photoKey: model.fields.photo?.key, size: 96)
            }
            if model.uploadingPhoto != nil {
                Circle().fill(Theme.colors.ground.opacity(0.5))
                ProgressView().tint(Theme.colors.text)
            }
        }
        .frame(width: 96, height: 96)
    }
}

/// The small pencil on a photo that opens editing.
struct EditBadge: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "pencil")
            .font(.system(size: size * 0.5, weight: .bold))
            .foregroundStyle(Theme.colors.text)
            .frame(width: size, height: size)
            .background(Theme.colors.surfaceRaised, in: .circle)
            .overlay { Circle().strokeBorder(Theme.colors.ground, lineWidth: 2) }
            .accessibilityHidden(true)
    }
}
