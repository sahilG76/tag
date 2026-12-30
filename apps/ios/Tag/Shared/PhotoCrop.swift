import ImageIO
import UIKit

/// The square of a photo inside Move and Scale's circle. The photo always covers the circle.
///
/// Sizes and rectangles are in the photo's own points, upright; offsets are the photo's scroll offsets on screen.
nonisolated struct PhotoCrop: Equatable {
    /// How far past filling the circle a photo can be zoomed.
    static let zoomRange: CGFloat = 5
    /// How far past filling the circle a double tap zooms.
    static let doubleTapZoom: CGFloat = 2.5
    /// The longest side of a cropped photo, in pixels.
    static let outputSide: CGFloat = 1080

    /// The photo's size, upright.
    let photo: CGSize
    /// The screen the photo is moved on, with the circle in its center.
    let screen: CGSize
    /// The circle's diameter on screen.
    let circle: CGFloat

    /// The zoom at which the photo's shorter side just fills the circle.
    var minimumZoom: CGFloat { circle / max(min(photo.width, photo.height), 1) }

    var maximumZoom: CGFloat { minimumZoom * Self.zoomRange }

    /// The space between the circle and the screen's edges.
    var margin: CGSize { CGSize(width: (screen.width - circle) / 2, height: (screen.height - circle) / 2) }

    /// The square of the photo inside the circle, moved back onto the photo when a drag or pinch went past its edge.
    ///
    /// - Parameters:
    ///   - offset: The photo's scroll offset.
    ///   - zoom: The photo's zoom.
    func square(offset: CGPoint, zoom: CGFloat) -> CGRect {
        let zoom = clamped(zoom: zoom)
        let offset = clamped(offset: offset, zoom: zoom)
        let side = circle / zoom
        return CGRect(
            x: (offset.x + margin.width) / zoom,
            y: (offset.y + margin.height) / zoom,
            width: side,
            height: side
        )
    }

    /// The zoom and scroll offset that put a square of the photo inside the circle.
    ///
    /// - Parameter square: A square of the photo, such as one from ``square(offset:zoom:)``.
    func position(of square: CGRect) -> (zoom: CGFloat, offset: CGPoint) {
        let zoom = clamped(zoom: circle / max(square.width, 1))
        let offset = CGPoint(x: square.minX * zoom - margin.width, y: square.minY * zoom - margin.height)
        return (zoom, clamped(offset: offset, zoom: zoom))
    }

    /// The largest square in the middle of the photo, where Move and Scale starts.
    var centeredSquare: CGRect {
        let side = min(photo.width, photo.height)
        return CGRect(x: (photo.width - side) / 2, y: (photo.height - side) / 2, width: side, height: side)
    }

    /// The scroll offset after zooming that keeps a point of the photo where it was on screen, as far as the circle stays covered.
    ///
    /// - Parameters:
    ///   - point: The point of the photo.
    ///   - location: Where on screen it stays.
    ///   - zoom: The new zoom.
    func offset(keeping point: CGPoint, at location: CGPoint, zoom: CGFloat) -> CGPoint {
        clamped(offset: CGPoint(x: point.x * zoom - location.x, y: point.y * zoom - location.y), zoom: zoom)
    }

    func clamped(zoom: CGFloat) -> CGFloat { min(max(zoom, minimumZoom), maximumZoom) }

    /// The nearest scroll offset at which the photo covers the circle.
    func clamped(offset: CGPoint, zoom: CGFloat) -> CGPoint {
        CGPoint(
            x: min(max(offset.x, -margin.width), max(photo.width * zoom - circle, 0) - margin.width),
            y: min(max(offset.y, -margin.height), max(photo.height * zoom - circle, 0) - margin.height)
        )
    }

    /// Cuts a square out of a photo.
    ///
    /// - Parameters:
    ///   - square: The part to keep, in the photo's points.
    ///   - photo: The photo, in any orientation.
    /// - Returns: The upright square, at most ``outputSide`` pixels a side and never enlarged.
    static func cut(_ square: CGRect, from photo: UIImage) -> UIImage {
        let side = max(min(square.width * photo.scale, outputSide).rounded(), 1)
        let scale = side / max(square.width, 1)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            photo.draw(in: CGRect(
                x: -square.minX * scale,
                y: -square.minY * scale,
                width: photo.size.width * scale,
                height: photo.size.height * scale
            ))
        }
    }
}

/// Reads picked photos for ``PhotoCrop``.
nonisolated enum PickedPhoto {
    private static let shortestSide: CGFloat = 3240
    private static let longestSide: CGFloat = 8192

    /// Decodes a picked photo upright, away from the main thread, shrinking one far larger than a profile photo needs.
    ///
    /// - Parameter data: The photo's data, in any format the system reads.
    /// - Returns: The photo, or `nil` when the data isn't a photo.
    @concurrent
    static func read(_ data: Data) async -> UIImage? {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
            let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
            min(width, height) > 0
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: decodedLongestSide(of: CGSize(width: width, height: height)),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// How many pixels the longer side of a photo is decoded at.
    static func decodedLongestSide(of size: CGSize) -> CGFloat {
        let longest = max(size.width, size.height)
        let scale = min(1, shortestSide / min(size.width, size.height), longestSide / longest)
        return (longest * scale).rounded(.up)
    }
}
