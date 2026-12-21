import DesignTokens
import SwiftUI

/// The Profile tab's root. With no boards yet it is the empty profile: who you are, and a way into Explore.
struct ProfileView: View {
    @Environment(APIStore.self) private var api
    @State private var profile: AccountProfile?

    /// Opens the Explore tab.
    let browseExplore: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                VStack(spacing: Theme.Spacing.space6) {
                    header
                    EmptyProfileCard(browseExplore: browseExplore)
                }
                .padding(.top, Theme.Spacing.space6)
                .padding(.bottom, 96)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .task(id: api.environment) {
            profile = try? await APIAccountBackend(api: api).profile()
        }
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 14) {
            if let profile {
                HStack(spacing: 14) {
                    ProfileAvatar(name: profile.name, photoKey: profile.photoKey, size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                            .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                            .foregroundStyle(Theme.colors.text)
                        if let username = profile.username {
                            Text("@\(username)")
                                .font(.custom(Theme.Typography.family, size: 13))
                                .foregroundStyle(Theme.colors.muted)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
            NavigationLink {
                SettingsView()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.colors.text)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Settings")
        }
        .frame(height: 56)
        .padding(.horizontal, Theme.Spacing.space6)
    }
}

/// The empty profile's dashed card: a stack of blank boards, "This is your profile" and Browse Explore.
private struct EmptyProfileCard: View {
    let browseExplore: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            stackedBoards
            Text("This is your profile")
                .font(.custom(Theme.Typography.family, size: 24).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Text("Make your first board. It starts private — share it with friends whenever you're ready.")
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 270)
            Button(action: browseExplore) {
                Label("Browse Explore", systemImage: "safari")
                    .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space6)
                    .frame(height: 52)
                    .background(Theme.colors.lavender, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, Theme.Spacing.space2)
        }
        .padding(Theme.Spacing.space8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.lg)
                .strokeBorder(Theme.colors.lineDashed, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        )
        .padding(.horizontal, Theme.Spacing.space4)
    }

    private var stackedBoards: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.line)
                .frame(width: 70, height: 90).rotationEffect(.degrees(-8)).offset(x: 10, y: 14)
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.lineStrong)
                .frame(width: 64, height: 80).rotationEffect(.degrees(6)).offset(x: 56)
            RoundedRectangle(cornerRadius: 10).fill(Theme.colors.line)
                .frame(width: 66, height: 86).rotationEffect(.degrees(-3)).offset(x: 96, y: 34)
        }
        .frame(width: 170, height: 130, alignment: .topLeading)
        .accessibilityHidden(true)
    }
}

#Preview {
    ProfileView {}
        .environment(APIStore())
        .environment(SessionModel(backend: APISessionBackend(api: APIStore())))
        .preferredColorScheme(.dark)
}
