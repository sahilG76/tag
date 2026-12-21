import UIKit

/// Photos picked on this device, by profile photo key, shown until the pipeline's sizes load from the image CDN.
@MainActor
enum PickedProfilePhotos {
    private static var images: [String: UIImage] = [:]

    /// Keeps a picked photo to show for its key.
    ///
    /// - Parameters:
    ///   - image: The photo as picked.
    ///   - photoKey: The key it was uploaded under.
    static func remember(_ image: UIImage, for photoKey: String) {
        images[photoKey] = image
    }

    /// The photo picked on this device for a key, if any.
    ///
    /// - Parameter photoKey: A profile photo key.
    static func image(for photoKey: String) -> UIImage? {
        images[photoKey]
    }
}
