import DesignTokens
import NukeUI
import SwiftUI

/// An uncropped product photo centered in the space it is given, with a blurred reflection of it filling any room left around it.
struct ExtendedProductPhoto: View {
    let image: ProductImage?
    let cdnWidth: CDNWidth

    var body: some View {
        GeometryReader { space in
            let photo = Self.photoSize(aspectRatio: image?.aspectRatio ?? ProductPhoto.fallbackAspectRatio, in: space.size)
            ProductPhoto(image: image, cdnWidth: cdnWidth)
                .backgroundExtensionEffect()
                .safeAreaPadding(.horizontal, (space.size.width - photo.width) / 2)
                .safeAreaPadding(.vertical, (space.size.height - photo.height) / 2)
        }
        .clipped()
    }

    /// The largest size a photo fits at without cropping.
    ///
    /// - Parameters:
    ///   - aspectRatio: The photo's width divided by its height.
    ///   - space: The space to fit it in.
    /// - Returns: The photo's size.
    static func photoSize(aspectRatio: CGFloat, in space: CGSize) -> CGSize {
        let width = min(space.width, space.height * aspectRatio)
        return CGSize(width: width, height: width / aspectRatio)
    }
}

/// A full, uncropped product photo at its own aspect ratio.
///
/// Until the photo loads it shows the blurhash, or a neutral fill when there is no blurhash or no photo at all.
struct ProductPhoto: View {
    let image: ProductImage?
    let cdnWidth: CDNWidth

    @State private var placeholder: UIImage?

    /// The ratio cards use when a product has no photo yet.
    static let fallbackAspectRatio: CGFloat = 4.0 / 5.0

    var body: some View {
        Theme.colors.surfaceRaised
            .aspectRatio(image?.aspectRatio ?? Self.fallbackAspectRatio, contentMode: .fit)
            .overlay {
                if let placeholder {
                    Image(uiImage: placeholder)
                        .resizable()
                }
            }
            .overlay {
                if let url = image?.url(cdnWidth) {
                    LazyImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { state in
                        if let photo = state.image {
                            photo.resizable()
                        }
                    }
                }
            }
            .task(id: image?.blurhash) {
                guard let blurhash = image?.blurhash else {
                    placeholder = nil
                    return
                }
                let decoded = await Task.detached(priority: .userInitiated) { BlurHash.image(from: blurhash) }.value
                guard !Task.isCancelled else { return }
                placeholder = decoded
            }
            .accessibilityHidden(true)
    }
}
