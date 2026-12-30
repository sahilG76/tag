import DesignTokens
import SwiftUI

/// Settings, pushed from Profile: Your style, then Sign out and Delete account.
struct SettingsView: View {
    @Environment(AccountStore.self) private var account
    @Environment(TagStore.self) private var tags
    @Environment(SessionModel.self) private var session
    @State private var confirmingDelete = false
    @State private var editingStyle = false
    #if DEBUG
    @State private var switchingEnvironment = false
    #endif

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: Theme.Spacing.space4) {
                    styleRow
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
        .sheet(isPresented: $editingStyle) {
            YourStyleView(backend: account.backend) { saved in
                editingStyle = false
                if saved { tags.post(.success("Your style saved")) }
            }
        }
    }

    private var styleRow: some View {
        SettingsRow(title: "Your style", color: Theme.colors.text, opensScreen: true) { editingStyle = true }
            .background(Theme.colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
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
                if opensScreen {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.colors.muted)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 52)
            .padding(.horizontal, Theme.Spacing.space4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The destructive confirm for Delete account. Calls `DELETE /v1/me`; the app shows Welcome once the account is gone.
///
/// Delete stays off until the person has typed their username.
private struct DeleteAccountSheet: View {
    @Environment(SessionModel.self) private var session
    @Environment(AccountStore.self) private var account
    @State private var typedUsername = ""
    @FocusState private var typingUsername: Bool

    var body: some View {
        DestructiveConfirmSheet(
            title: "Delete your account?",
            message: "Your profile, Tags, boards and friends will be deleted. This can't be undone.",
            actionTitle: "Delete account",
            isWorking: session.isDeletingAccount,
            error: session.deleteAccountError,
            canConfirm: account.profile?.hasUsername(typedUsername) ?? false
        ) {
            Task { await session.deleteAccount() }
        } check: {
            usernameCheck
        }
        .task { if account.profile == nil { await account.load() } }
    }

    private var usernameCheck: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(prompt)
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.text)
                .accessibilityHidden(true)
            ProfileFieldBox(isFocused: $typingUsername) {
                TextField(prompt, text: $typedUsername, prompt: Text("username").foregroundStyle(Theme.colors.muted))
                    .focused($typingUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .accessibilityLabel(prompt)
            }
        }
        .padding(.top, Theme.Spacing.space2)
    }

    private var prompt: String {
        guard let username = account.profile?.username else { return "Type your username to confirm" }
        return "Type your username, @\(username), to confirm"
    }
}

#Preview {
    let api = APIStore()
    NavigationStack {
        SettingsView()
    }
    .environment(api)
    .environment(AccountStore(backend: APIAccountBackend(api: api)))
    .environment(TagStore.live(api: api, accountID: nil))
    .environment(SessionModel(backend: APISessionBackend(api: api)))
    .preferredColorScheme(.dark)
}
