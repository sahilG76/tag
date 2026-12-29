import DesignTokens
import PhotosUI
import SwiftUI

/// Make your profile: photo, name, username with a live check, and pronouns.
struct MakeProfileView: View {
    @Environment(SessionModel.self) private var session
    @State private var model: MakeProfileModel
    @State private var photoItem: PhotosPickerItem?
    @FocusState private var editingUsername: Bool

    init(backend: any AccountBackend) {
        _model = State(initialValue: MakeProfileModel(backend: backend))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            if model.loadFailed {
                RetryView(message: MakeProfileModel.loadFailedMessage) { Task { await model.load() } }
            } else if model.isLoading {
                ProgressView().tint(Theme.colors.muted)
            } else {
                form
            }
        }
        .task { await model.load() }
        .task(id: model.normalizedUsername) {
            try? await Task.sleep(for: MakeProfileModel.checkDelay)
            guard !Task.isCancelled else { return }
            await model.checkUsername()
        }
        .onChange(of: model.username) { model.usernameChanged() }
        .onChange(of: photoItem) {
            guard let item = photoItem else { return }
            photoItem = nil
            Task { await model.pickPhoto(try? await item.loadTransferable(type: Data.self)) }
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                    OnboardingHeader(
                        screen: .makeProfile,
                        title: "Make your profile",
                        message: "This is how friends will find and recognize you."
                    )
                    VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                        photoPicker
                        ProfileField("Name", error: model.nameTooLong ? MakeProfileModel.nameTooLongMessage : nil) {
                            TextField("", text: $model.name, prompt: Text("Your name").foregroundStyle(Theme.colors.muted))
                                .textContentType(.name)
                                .textInputAutocapitalization(.words)
                        }
                        UsernameField(
                            username: $model.username,
                            isFocused: $editingUsername,
                            status: model.usernameStatus,
                            handle: model.normalizedUsername
                        ) { suggestion in
                            Task { await model.useSuggestion(suggestion) }
                        }
                        ProfileField(
                            "Pronouns",
                            optional: true,
                            footnote: "Shown on your profile. Never used for what you see.",
                            error: model.pronounsTooLong ? MakeProfileModel.pronounsTooLongMessage : nil
                        ) {
                            TextField(
                                "",
                                text: $model.pronouns,
                                prompt: Text("e.g. he/him, she/her, they/them").foregroundStyle(Theme.colors.muted)
                            )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        }
                        Text("Name comes from your Apple or Google account — edit it if you like. Photo is optional.")
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.muted)
                    }
                    .padding(.horizontal, Theme.Spacing.space6)
                }
                .padding(.bottom, Theme.Spacing.space4)
            }
            .scrollDismissesKeyboard(.interactively)
            .keepsUsernameVisible(status: model.usernameStatus, isFocused: editingUsername)
            VStack(spacing: Theme.Spacing.space2) {
                if let error = model.saveError { InlineError(message: error) }
                OnboardingPrimaryButton(title: "Continue", isEnabled: model.canContinue, isWorking: model.isSaving) {
                    Task {
                        if await model.save() { session.showOnboardingStep(.taste) }
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.space6)
            .padding(.top, Theme.Spacing.space4)
            .padding(.bottom, Theme.Spacing.space4)
        }
    }

    private var photoPicker: some View {
        VStack(spacing: Theme.Spacing.space2) {
            PhotosPicker(selection: $photoItem, matching: .images) {
                photoCircle
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.hasPhoto ? "Change photo" : "Add a photo")
            if let failure = model.photoFailure {
                InlineError(message: failure.message)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var photoCircle: some View {
        ZStack {
            if let image = model.shownPhoto {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 80, height: 80)
                    .clipShape(Circle())
                    .contentShape(.circle)
                if model.uploadingPhoto != nil {
                    Circle().fill(Theme.colors.ground.opacity(0.5))
                    ProgressView().tint(Theme.colors.text)
                }
            } else if let photoKey = model.savedPhotoKey {
                ProfileAvatar(name: model.name, photoKey: photoKey, size: 80)
                    .contentShape(.circle)
            } else {
                Circle()
                    .fill(Theme.colors.surface)
                    .overlay(Circle().strokeBorder(Theme.colors.lineDashed, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
                VStack(spacing: Theme.Spacing.space1) {
                    Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                    Text("Photo").font(Theme.Typography.overline.font)
                }
                .foregroundStyle(Theme.colors.text)
            }
        }
        .frame(width: 80, height: 80)
    }
}

/// A pill chip: cream with ink text when on, surface with a strong outline when off.
struct ChipButtonStyle: ButtonStyle {
    let isOn: Bool
    var height: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.custom(Theme.Typography.family, size: 14).weight(.medium))
            .foregroundStyle(isOn ? Theme.colors.ink : Theme.colors.text)
            .padding(.horizontal, Theme.Spacing.space4)
            .frame(height: height)
            .background(isOn ? Theme.colors.text : Theme.colors.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(isOn ? Theme.colors.text : Theme.colors.lineStrong))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A full-screen error with Try again.
struct RetryView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.space3) {
            Text(message)
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.redText)
                .multilineTextAlignment(.center)
            Button("Try again", action: retry)
                .buttonStyle(.borderedProminent)
                .tint(Theme.colors.lavender)
                .foregroundStyle(Theme.colors.ink)
        }
        .padding(Theme.Spacing.space6)
    }
}
