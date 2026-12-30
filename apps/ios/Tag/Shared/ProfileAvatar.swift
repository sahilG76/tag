import DesignTokens
import Nuke
import NukeUI
import OSLog
import SwiftUI

/// A round profile photo from the image CDN, or the name's initial on lavender when there is no photo.
struct ProfileAvatar: View {
    private static let log = Logger(subsystem: "com.sahbuilds.tag", category: "profile-photo")

    let name: String
    let photoKey: String?
    let size: CGFloat

    /// The square sizes, in pixels, the pipeline makes of each profile photo.
    enum PhotoWidth: Int {
        case small = 96
        case medium = 240
        case large = 480
    }

    /// The URL of one of a profile photo's sizes.
    ///
    /// - Parameters:
    ///   - photoKey: The photo's prefix from `GET /v1/me`.
    ///   - width: One of the sizes the pipeline makes.
    ///   - base: The CDN origin, from the `TagImageBaseURL` Info.plist key by default.
    /// - Returns: `<base>/<photoKey>/<width>.webp`, or `nil` when the build has no CDN configured.
    static func url(photoKey: String, width: PhotoWidth, base: URL? = ProductImage.cdnBaseURL) -> URL? {
        base?.appending(path: photoKey).appending(path: "\(width.rawValue).webp")
    }

    /// The image request for one of a profile photo's sizes. It skips the local HTTP cache: a photo answers `404` until the
    /// pipeline has resized it, and that `404` must not stand in for the photo once it exists. Loaded photos still come from
    /// the image pipeline's own caches.
    ///
    /// - Parameters:
    ///   - photoKey: The photo's prefix from `GET /v1/me`.
    ///   - width: One of the sizes the pipeline makes.
    ///   - base: The CDN origin, from the `TagImageBaseURL` Info.plist key by default.
    /// - Returns: The request, or `nil` when the build has no CDN configured.
    static func imageRequest(photoKey: String, width: PhotoWidth, base: URL? = ProductImage.cdnBaseURL) -> ImageRequest? {
        url(photoKey: photoKey, width: width, base: base).map {
            ImageRequest(urlRequest: URLRequest(url: $0, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    /// Shows a photo picked on this device under its key at once, while the pipeline is still making its sizes.
    ///
    /// - Parameters:
    ///   - image: The picked photo.
    ///   - photoKey: The key it was saved under.
    static func remember(_ image: UIImage, photoKey: String) {
        for width in [PhotoWidth.small, .medium] {
            guard let request = imageRequest(photoKey: photoKey, width: width) else { continue }
            ImagePipeline.shared.cache.storeCachedImage(ImageContainer(image: image), for: request, caches: [.memory])
        }
    }

    var body: some View {
        initials
            .overlay {
                if let photoKey, let request = Self.imageRequest(photoKey: photoKey, width: size > 48 ? .medium : .small) {
                    LazyImage(request: request) { state in
                        if let image = state.image {
                            image.resizable().scaledToFill()
                        }
                    }
                    .onCompletion { result in
                        if case .failure(let error) = result {
                            Self.log.debug("Profile photo \(request.url?.absoluteString ?? "", privacy: .private) failed: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    private var initials: some View {
        Circle()
            .fill(Theme.colors.lavender)
            .overlay {
                Text(name.first.map { String($0).uppercased() } ?? "")
                    .font(.custom(Theme.Typography.family, fixedSize: size * 0.4).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
            }
    }
}
