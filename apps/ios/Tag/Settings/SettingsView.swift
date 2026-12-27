import DesignTokens
import SwiftUI

/// Settings, pushed from Profile: editing your profile and Taste picks, then Sign out and Delete account.
struct SettingsView: View {
    var profile: AccountProfile?
    var editing: ProfileEditing?

    @Environment(SessionModel.self) private var session
    @State private var confirmingDelete = false
    #if DEBUG
    @State private var switchingEnvironment = false
    #endif

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: Theme.Spacing.space4) {
                    if let editing { editingRows(editing) }
                    accountRows
                }
                .padding(Theme.Spacing.space4)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .sheet(isPresented: $confirmingDelete, onDismiss: session.clearDeleteAccountError) {
            DeleteAccountSheet()
        }
    }

    private var accountRows: some View {
        VStack(spacing: 0) {
            SettingsRow(title: "Sign out", color: Theme.colors.text) {
                Task { await session.signOut() }
            }
            Divider().overlay(Theme.colors.line)
            SettingsRow(title: "Delete account", color: Theme.colors.redText) {
                confirmingDelete = true
            }
            #if DEBUG
            Divider().overlay(Theme.colors.line)
            SettingsRow(title: "API environment (debug)", color: Theme.colors.muted) {
                switchingEnvironment = true
            }
            .sheet(isPresented: $switchingEnvironment) { DevEnvironmentView() }
            #endif
        }
        .background(Theme.colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }

    private func editingRows(_ editing: ProfileEditing) -> some View {
        VStack(spacing: 0) {
            if editing.entry == .settings, let profile {
                Button(action: editing.editProfile) {
                    HStack(spacing: Theme.Spacing.space3) {
                        ProfileAvatar(name: profile.name, photoKey: profile.photoKey, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                                .foregroundStyle(Theme.colors.text)
                            Text("Edit profile")
                                .font(.custom(Theme.Typography.family, size: 13))
                                .foregroundStyle(Theme.colors.muted)
                        }
                        Spacer(minLength: 0)
                        SettingsChevron()
                    }
                    .padding(Theme.Spacing.space4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().overlay(Theme.colors.line)
            }
            SettingsRow(title: "Taste picks", color: Theme.colors.text, opensScreen: true, action: editing.editTaste)
        }
        .background(Theme.colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }
}

private struct SettingsRow: View {
    let title: String
    let color: Color
    var opensScreen = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.space3) {
                Text(title)
                    .font(Theme.Typography.body.font)
                    .foregroundStyle(color)
                Spacer(minLength: 0)
                if opensScreen { SettingsChevron() }
            }
            .frame(minHeight: 52)
            .padding(.horizontal, Theme.Spacing.space4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SettingsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.colors.muted)
            .accessibilityHidden(true)
    }
}

/// The destructive confirm for Delete account. Calls `DELETE /v1/me`; the app shows Welcome once the account is gone.
private struct DeleteAccountSheet: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        DestructiveConfirmSheet(
            title: "Delete your account?",
            message: "Your profile, Tags, boards and friends will be deleted. This can't be undone.",
            actionTitle: "Delete account",
            isWorking: session.isDeletingAccount,
            error: session.deleteAccountError
        ) {
            Task { await session.deleteAccount() }
        }
    }
}

#Preview {
    NavigationStack {
        SettingsView()
    }
    .environment(APIStore())
    .environment(SessionModel(backend: APISessionBackend(api: APIStore())))
    .preferredColorScheme(.dark)
}
