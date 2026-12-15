import DesignTokens
import NukeUI
import SwiftUI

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
