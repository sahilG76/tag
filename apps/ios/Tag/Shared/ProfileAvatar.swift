import DesignTokens
import Nuke
import NukeUI
import OSLog
import SwiftUI

/// A round profile photo from the image CDN, or the name's initial on lavender when there is no photo. A photo picked on
/// this device shows until its size loads, and the CDN is asked again every ``pickedRetryDelay`` until then.
struct ProfileAvatar: View {
    private static let log = Logger(subsystem: "com.sahbuilds.tag", category: "profile-photo")

    /// How long to wait before asking the CDN again for a picked photo that isn't resized yet.
    static let pickedRetryDelay: Duration = .seconds(2)
    /// How many times to ask the CDN again for a picked photo.
    static let pickedRetryLimit = 30

    let name: String
    let photoKey: String?
    let size: CGFloat

    @State private var attempt = 0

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

    var body: some View {
        placeholder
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
                            retryWhilePicked(photoKey)
                        }
                    }
                    .id(attempt)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    @ViewBuilder private var placeholder: some View {
        if let photoKey, let picked = PickedProfilePhotos.image(for: photoKey) {
            Image(uiImage: picked).resizable().scaledToFill()
        } else {
            initials
        }
    }

    private func retryWhilePicked(_ photoKey: String) {
        guard PickedProfilePhotos.image(for: photoKey) != nil, attempt < Self.pickedRetryLimit else { return }
        Task {
            try? await Task.sleep(for: Self.pickedRetryDelay)
            attempt += 1
        }
    }

    private var initials: some View {
        Circle()
            .fill(Theme.colors.lavender)
            .overlay {
                Text(name.first.map { String($0).uppercased() } ?? "")
                    .font(.custom(Theme.Typography.family, size: size * 0.4).weight(.bold))
                    .foregroundStyle(Theme.colors.ink)
            }
    }
}
