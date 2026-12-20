import DesignTokens
import SwiftUI

/// Welcome: a staged profile preview and Continue with Google. Room is left above it for Continue with Apple.
struct WelcomeView: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.colors.ground.ignoresSafeArea()
            StagedProfile()
                .frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea(edges: .top)
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                Text("tag")
                    .font(Theme.Typography.display.font)
                    .foregroundStyle(Theme.colors.text)
                    .accessibilityLabel("Tag")
                Text("Your taste,\nall in one place.")
                    .font(Theme.Typography.title.font)
                    .foregroundStyle(Theme.colors.text)
                Text("Collect products from any store into boards. Share them with friends — not strangers.")
                    .font(Theme.Typography.body.font)
                    .foregroundStyle(Theme.colors.muted)
                signInButtons
                    .padding(.top, Theme.Spacing.space3)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, Theme.Spacing.space6)
        }
    }

    private var signInButtons: some View {
        VStack(spacing: Theme.Spacing.space2) {
            Button {
                Task { await session.signIn(with: GoogleSignInProvider.credential) }
            } label: {
                ZStack {
                    Text("Continue with Google").opacity(session.isSigningIn ? 0 : 1)
                    if session.isSigningIn { ProgressView().tint(Theme.colors.text) }
                }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .frame(maxWidth: .infinity, minHeight: 52)
                .overlay(Capsule().strokeBorder(Theme.colors.lineStrong))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(session.isSigningIn)
            if let error = session.signInError {
                Text(error)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
    }
}

/// The staged "rio's Tags" preview behind Welcome: a Compact masonry of photo placeholders fading into the ground.
private struct StagedProfile: View {
    private static let columns: [[CGFloat]] = [
        [1.25, 1.4, 0.8, 1.0, 1.5],
        [0.9, 1.3, 1.45, 0.75, 1.2],
        [0.7, 1.35, 1.0, 0.85, 1.4, 0.9],
    ]

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(Self.columns.indices, id: \.self) { column in
                VStack(spacing: 6) {
                    ForEach(Self.columns[column].indices, id: \.self) { row in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Theme.colors.surfaceRaised)
                            .aspectRatio(1 / Self.columns[column][row], contentMode: .fit)
                    }
                }
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 104)
        .frame(height: 520, alignment: .top)
        .clipped()
        .overlay(alignment: .topLeading) {
            ownerChip
                .padding(.leading, 14)
                .padding(.top, 62)
        }
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [Theme.colors.ground.opacity(0), Theme.colors.ground], startPoint: .top, endPoint: .bottom)
                .frame(height: 200)
        }
        .accessibilityHidden(true)
    }

    private var ownerChip: some View {
        HStack(spacing: Theme.Spacing.space2) {
            Text("R")
                .font(.custom(Theme.Typography.family, size: 11).weight(.bold))
                .foregroundStyle(Theme.colors.ink)
                .frame(width: 22, height: 22)
                .background(Theme.colors.lavender, in: Circle())
            Text("rio's Tags")
                .font(Theme.Typography.overline.font)
                .foregroundStyle(Theme.colors.text)
            Text("· 214")
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
        }
        .padding(.leading, 4)
        .padding(.trailing, Theme.Spacing.space3)
        .frame(height: 30)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.colors.line))
    }
}

#Preview {
    WelcomeView()
        .environment(SessionModel(backend: APISessionBackend(api: APIStore())))
        .preferredColorScheme(.dark)
}
