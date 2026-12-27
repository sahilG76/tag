import DesignTokens
import PhotosUI
import SwiftUI

/// Edit profile: your photo, name, username and pronouns, saved together. Cancel asks first when something changed.
struct EditProfileView: View {
    @State private var model: EditProfileModel
    @State private var pickingPhoto = false
    @State private var photoItem: PhotosPickerItem?
    private let close: (Bool) -> Void

    /// - Parameters:
    ///   - model: The fields being edited.
    ///   - close: Closes the sheet, told whether the profile was saved.
    init(model: EditProfileModel, close: @escaping (Bool) -> Void) {
        _model = State(initialValue: model)
        self.close = close
    }

    var body: some View {
        EditSheet(
            title: "Edit profile",
            hasChanges: model.hasChanges,
            canSave: model.canSave,
            isSaving: model.isSaving,
            saveError: model.saveError,
            confirmingDiscard: $model.confirmingDiscard,
            save: { Task { if await model.save() { close(true) } } },
            close: { close(false) }
        ) {
            form
        }
        .task(id: model.normalizedUsername) {
            guard model.fields != model.saved || model.usernameStatus != .empty else { return }
            await model.usernameChanged()
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) {
            guard let item = photoItem else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                model.fields.photo = .picked(image)
            }
        }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                photo
                ProfileField("Name", error: model.nameTooLong ? MakeProfileModel.nameTooLongMessage : nil) {
                    TextField("", text: $model.fields.name, prompt: Text("Your name").foregroundStyle(Theme.colors.muted))
                        .textContentType(.name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                UsernameField(username: $model.fields.username, status: model.usernameStatus, handle: model.normalizedUsername) {
                    model.fields.username = $0
                }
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
    }

    private var photo: some View {
        Button {
            if model.fields.photo == .none { pickingPhoto = true } else { model.choosingPhotoAction = true }
        } label: {
            VStack(spacing: Theme.Spacing.space3) {
                photoCircle
                    .compositingGroup()
                    .overlay(alignment: .bottomTrailing) { EditBadge(size: 32) }
                Text(model.fields.photo == .none ? "Add a photo" : "Change photo")
                    .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .confirmationDialog("Profile photo", isPresented: $model.choosingPhotoAction) {
            Button("Choose a new photo") { pickingPhoto = true }
            Button("Remove photo", role: .destructive) { model.fields.photo = .none }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var photoCircle: some View {
        let size: CGFloat = 96
        switch model.fields.photo {
        case .none:
            ProfileAvatar(name: model.fields.name, photoKey: nil, size: size)
        case .saved(let key):
            ProfileAvatar(name: model.fields.name, photoKey: key, size: size)
        case .picked(let image):
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        }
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
