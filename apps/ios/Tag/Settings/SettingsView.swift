import DesignTokens
import SwiftUI

/// Settings, pushed from Profile: Sign out and Delete account until the full Settings design exists.
struct SettingsView: View {
    @Environment(SessionModel.self) private var session
    @State private var confirmingDelete = false
    #if DEBUG
    @State private var switchingEnvironment = false
    #endif

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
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
            .padding(Theme.Spacing.space4)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .sheet(isPresented: $confirmingDelete, onDismiss: session.clearDeleteAccountError) {
            DeleteAccountSheet()
        }
    }
}

private struct SettingsRow: View {
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typography.body.font)
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.space4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
