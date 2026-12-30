import DesignTokens
import SwiftUI

/// Welcome: a staged profile preview and Continue with Google. Room is left above it for Continue with Apple. The preview
/// gives way to larger text, and words taller than the screen scroll above the button.
struct WelcomeView: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                StagedProfile()
                words
                signInButtons
            }
            VStack(spacing: 0) {
                words
                signInButtons
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            VStack(spacing: 0) {
                ScrollView { words.padding(.top, Theme.Spacing.space4) }
                signInButtons
            }
        }
        .background(Theme.colors.ground.ignoresSafeArea())
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            TagLogo()
            Text("Your taste,\nall in one place.")
                .font(Theme.Typography.title.font)
                .foregroundStyle(Theme.colors.text)
            Text("Collect products from any store into boards. Share them with friends — not strangers.")
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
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
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 28)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space6)
    }
}

/// The staged "rio's Tags" preview above Welcome's words: the owner chip over a Compact masonry of product photos that
/// starts at the top edge of the screen, fills the room left and is fully faded into the ground where the words start. It needs ``minHeight`` to fit the chip
/// and some of the photos.
private struct StagedProfile: View {
    private static let minHeight: CGFloat = 120

    private static let columns: [[StagedPhoto]] = [
        [
            StagedPhoto(boxRatio: 1.25, photo: "p/c5458f60beaf3d06c2d119ba6f696d1d729135cbed03322a64dcdb62d7f13eee", width: 1366, height: 1708),
            StagedPhoto(boxRatio: 1.4, photo: "p/fb877b8f9c7325f1bdb6a75feacc7b7683eab40f43be72b0ff6d21a2f824e534", width: 1600, height: 2000),
            StagedPhoto(boxRatio: 0.8, photo: "p/542a32c1f3631c357b486ac27626f136ee2ffae1b42744a8fd0f060a83efadc1", width: 859, height: 1074),
            StagedPhoto(boxRatio: 1.0, photo: "p/38e7f85ed65155589512d4ad504c853ff8d1ec1f9f41c467f68a9b52b5cb96f8", width: 2000, height: 2000),
            StagedPhoto(boxRatio: 1.5, photo: "p/39474758c3ce24e930276cd3ea8fa3ec24b2d21476014046e57c1d0d0c59481b", width: 2048, height: 2560),
        ],
        [
            StagedPhoto(boxRatio: 0.9, photo: "p/609beb17dc3b067e0aac1db0b1fe8ec154442e201ad676797f100ef5248f581f", width: 800, height: 1012),
            StagedPhoto(boxRatio: 1.3, photo: "p/bd915b786cf000e1e6d5623e1461beb83dd6da9b43d3b3f2eb44b83de8349848", width: 1200, height: 1500),
            StagedPhoto(boxRatio: 1.45, photo: "p/5079fdd7d6fab42626e41f590e5bbda75b090ce49bdc5070202eca2dee82bbb2", width: 1200, height: 1500),
            StagedPhoto(boxRatio: 0.75, photo: "p/eeb6bf7e23759a51a438ffb51682b351c00ab592b7a6a79a811c9db94a9a5165", width: 1200, height: 1500),
            StagedPhoto(boxRatio: 1.2, photo: "p/e31a1498bb6a99fbcabf8650127ad71736174ded451f8d76dea969c2e4b1c333", width: 1692, height: 2018),
        ],
        [
            StagedPhoto(boxRatio: 0.7, photo: "p/10f91f0eadd96947e35e8363c383f79f41292da927d8809b808fb2425fa860ba", width: 1560, height: 2000),
            StagedPhoto(boxRatio: 1.35, photo: "p/37b5e5df7cf6939f5492336357c740243f9f6f0956b9fb235c39a4d27cb0c5db", width: 1264, height: 1580),
            StagedPhoto(boxRatio: 1.0, photo: "p/deb17bf3b035fbe83740dfee899f0159346ed5d413c4f6857a056737c26c902b", width: 1200, height: 1500),
            StagedPhoto(boxRatio: 0.85, photo: "p/14d09981422054a050303962262196961f46c1d84251219cc7d79b21d1b9b6d9", width: 1600, height: 2000),
            StagedPhoto(boxRatio: 1.4, photo: "p/b4cbfeba3a2f5d318224c06a39ca3b58e51183a7f4527d77205fc584310cd08a", width: 1600, height: 2000),
            StagedPhoto(boxRatio: 0.9, photo: "p/9fb7903878016ff80db0424bf0e4ce988e32c10700559a3ce92951d49e64012b", width: 2048, height: 2560),
        ],
    ]

    var body: some View {
        ZStack(alignment: .topLeading) {
            photos
                .ignoresSafeArea(edges: .top)
            ownerChip
                .padding(.leading, 14)
        }
        .frame(minHeight: Self.minHeight, idealHeight: Self.minHeight, maxHeight: .infinity, alignment: .top)
        .statusBarFade()
        .accessibilityHidden(true)
    }

    private var photos: some View {
        HStack(alignment: .top, spacing: PhotoGrid.gap) {
            ForEach(Self.columns.indices, id: \.self) { column in
                VStack(spacing: PhotoGrid.gap) {
                    ForEach(Self.columns[column].indices, id: \.self) { row in
                        let photo = Self.columns[column][row]
                        CoverPhoto(image: photo.image, cdnWidth: .default)
                            .aspectRatio(1 / photo.boxRatio, contentMode: .fit)
                            .clipShape(.rect(cornerRadius: PhotoGrid.welcomeRadius))
                    }
                }
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [Theme.colors.ground.opacity(0), Theme.colors.ground], startPoint: .top, endPoint: .bottom)
                .frame(height: 200)
        }
        .clipped()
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

/// One box of the staged grid and the catalog photo that fills it, cropped around its center.
private struct StagedPhoto {
    /// The box's height over its width.
    let boxRatio: CGFloat
    let image: ProductImage

    init(boxRatio: CGFloat, photo key: String, width: Int, height: Int) {
        self.boxRatio = boxRatio
        image = ProductImage(key: key, width: width, height: height, blurhash: nil)
    }
}

#Preview {
    WelcomeView()
        .environment(SessionModel(backend: APISessionBackend(api: APIStore())))
        .preferredColorScheme(.dark)
}
