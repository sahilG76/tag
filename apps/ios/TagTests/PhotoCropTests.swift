import CoreGraphics
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

@testable import Tag

struct PhotoCropTests {
    nonisolated private static let screen = CGSize(width: 400, height: 800)
    nonisolated private static let shapes = [
        CGSize(width: 4032, height: 3024),
        CGSize(width: 3024, height: 4032),
        CGSize(width: 8192, height: 900),
        CGSize(width: 600, height: 7000),
        CGSize(width: 40, height: 30),
        CGSize(width: 1000, height: 1000),
    ]

    private func crop(_ photo: CGSize) -> PhotoCrop { PhotoCrop(photo: photo, screen: Self.screen, circle: 360) }

    @Test(arguments: shapes) func startsWithTheLargestSquareInTheMiddle(photo: CGSize) {
        let crop = crop(photo)
        let start = crop.position(of: crop.centeredSquare)
        #expect(start.zoom == crop.minimumZoom)
        #expect(crop.square(offset: start.offset, zoom: start.zoom).isClose(to: crop.centeredSquare))
        #expect(abs(crop.centeredSquare.width - min(photo.width, photo.height)) < 0.01)
    }

    @Test(arguments: shapes) func theSquareStaysOnThePhotoHoweverFarItIsPushed(photo: CGSize) {
        let crop = crop(photo)
        let whole = CGRect(origin: .zero, size: photo).insetBy(dx: -0.01, dy: -0.01)
        for zoom in [crop.minimumZoom / 3, crop.minimumZoom, crop.minimumZoom * 2, crop.maximumZoom * 3] {
            for offset in [CGPoint(x: -9999, y: -9999), CGPoint(x: 1e6, y: 1e6), CGPoint(x: -9999, y: 1e6), .zero] {
                let square = crop.square(offset: offset, zoom: zoom)
                #expect(whole.contains(square))
                #expect(abs(square.width - square.height) < 0.01)
            }
        }
    }

    @Test func draggingMovesTheSquareByTheSameDistanceOnThePhoto() {
        let crop = crop(CGSize(width: 4000, height: 2000))
        let start = crop.position(of: crop.centeredSquare)
        let square = crop.square(offset: CGPoint(x: start.offset.x + 90, y: start.offset.y), zoom: start.zoom)
        #expect(square.isClose(to: CGRect(x: 1500, y: 0, width: 2000, height: 2000)))
    }

    @Test func zoomingInKeepsASmallerSquare() {
        let crop = crop(CGSize(width: 4000, height: 2000))
        let wanted = CGRect(x: 2500, y: 300, width: 800, height: 800)
        let position = crop.position(of: wanted)
        #expect(abs(position.zoom / crop.minimumZoom - 2.5) < 0.001)
        #expect(crop.square(offset: position.offset, zoom: position.zoom).isClose(to: wanted))
    }

    @Test func theSameSquareStaysChosenWhenTheScreenChangesSize() {
        let wanted = CGRect(x: 2500, y: 300, width: 800, height: 800)
        let wide = PhotoCrop(photo: CGSize(width: 4000, height: 2000), screen: CGSize(width: 800, height: 700), circle: 420)
        let position = wide.position(of: wanted)
        #expect(wide.square(offset: position.offset, zoom: position.zoom).isClose(to: wanted))
    }

    @Test func aDoubleTapKeepsThePointUnderTheFinger() {
        let crop = crop(CGSize(width: 4000, height: 2000))
        let point = CGPoint(x: 2000, y: 1000), location = CGPoint(x: 220, y: 380)
        let zoom = crop.minimumZoom * PhotoCrop.doubleTapZoom
        let offset = crop.offset(keeping: point, at: location, zoom: zoom)
        #expect(abs(point.x * zoom - offset.x - location.x) < 0.01)
        #expect(abs(point.y * zoom - offset.y - location.y) < 0.01)
    }

    @Test func aDoubleTapPastTheEdgeStillCoversTheCircle() {
        let crop = crop(CGSize(width: 4000, height: 2000))
        let offset = crop.offset(keeping: .zero, at: CGPoint(x: 390, y: 790), zoom: crop.minimumZoom)
        #expect(offset == crop.clamped(offset: offset, zoom: crop.minimumZoom))
        #expect(offset == CGPoint(x: -crop.margin.width, y: -crop.margin.height))
    }

    @Test func aLargeCutIs1080PixelsAndASmallOneIsNotEnlarged() {
        let photo = TestPhoto.quadrants(CGSize(width: 1600, height: 1200))
        let large = PhotoCrop.cut(CGRect(x: 0, y: 0, width: 1200, height: 1200), from: photo)
        #expect(large.size == CGSize(width: 1080, height: 1080))
        #expect(large.scale == 1)
        let small = PhotoCrop.cut(CGRect(x: 0, y: 0, width: 20, height: 20), from: photo)
        #expect(small.size == CGSize(width: 20, height: 20))
    }

    @Test func cutsOnlyTheChosenSquare() {
        let photo = TestPhoto.quadrants(CGSize(width: 400, height: 200))
        #expect(PhotoCrop.cut(CGRect(x: 0, y: 0, width: 100, height: 100), from: photo).corners == [.red, .red, .red, .red])
        #expect(PhotoCrop.cut(CGRect(x: 150, y: 50, width: 100, height: 100), from: photo).corners == [.red, .green, .blue, .yellow])
        #expect(PhotoCrop.cut(CGRect(x: 300, y: 100, width: 100, height: 100), from: photo).corners == [.yellow, .yellow, .yellow, .yellow])
    }

    @Test func cutsAnUnnormalizedPhotoAsItIsSeen() throws {
        let stored = try #require(TestPhoto.quadrants(CGSize(width: 400, height: 200)).cgImage)
        let photo = UIImage(cgImage: stored, scale: 1, orientation: .right)
        #expect(photo.size == CGSize(width: 200, height: 400))
        #expect(PhotoCrop.cut(CGRect(x: 0, y: 100, width: 200, height: 200), from: photo).corners == [.blue, .red, .yellow, .green])
    }

    @Test(arguments: [
        (1, [TestPhoto.Color.red, .green, .blue, .yellow]),
        (2, [.green, .red, .yellow, .blue]),
        (3, [.yellow, .blue, .green, .red]),
        (4, [.blue, .yellow, .red, .green]),
        (5, [.red, .blue, .green, .yellow]),
        (6, [.blue, .red, .yellow, .green]),
        (7, [.yellow, .green, .blue, .red]),
        (8, [.green, .yellow, .red, .blue]),
    ])
    func readsEveryOrientationUpright(orientation: Int, corners: [TestPhoto.Color]) async throws {
        let data = try #require(TestPhoto.jpeg(CGSize(width: 400, height: 200), orientation: orientation))
        let photo = try #require(await PickedPhoto.read(data))
        #expect(photo.imageOrientation == .up)
        #expect(photo.size == (orientation < 5 ? CGSize(width: 400, height: 200) : CGSize(width: 200, height: 400)))
        let crop = crop(photo.size)
        #expect(PhotoCrop.cut(crop.centeredSquare, from: photo).corners == corners)
    }

    @Test func refusesAFileThatIsNotAPhoto() async {
        #expect(await PickedPhoto.read(Data("not an image".utf8)) == nil)
    }

    @Test func decodesOnlyVeryLargePhotosSmaller() {
        #expect(PickedPhoto.decodedLongestSide(of: CGSize(width: 40, height: 30)) == 40)
        #expect(PickedPhoto.decodedLongestSide(of: CGSize(width: 4032, height: 3024)) == 4032)
        #expect(PickedPhoto.decodedLongestSide(of: CGSize(width: 6048, height: 8064)) == 4320)
        #expect(PickedPhoto.decodedLongestSide(of: CGSize(width: 16384, height: 3628)) == 8192)
    }
}

@MainActor
struct CropScrollViewTests {
    private let view: CropScrollView

    init() {
        view = CropScrollView(photo: TestPhoto.quadrants(CGSize(width: 800, height: 400)))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.circle = 360
        view.layoutIfNeeded()
    }

    private func perform(_ name: String) throws -> Bool {
        let action = try #require(view.accessibilityCustomActions?.first { $0.name == name })
        let handler = try #require(action.actionHandler)
        return handler(action)
    }

    @Test func opensOnTheMiddleOfThePhoto() throws {
        #expect(try #require(view.square).isClose(to: CGRect(x: 200, y: 0, width: 400, height: 400)))
        #expect(view.accessibilityLabel == "Photo")
        #expect(view.accessibilityValue == "Zoomed to 100 percent")
    }

    @Test func voiceOverZoomsInAndBackAroundTheMiddle() throws {
        view.accessibilityIncrement()
        #expect(view.accessibilityValue == "Zoomed to 125 percent")
        #expect(try #require(view.square).isClose(to: CGRect(x: 240, y: 40, width: 320, height: 320)))
        view.accessibilityDecrement()
        view.accessibilityDecrement()
        #expect(view.accessibilityValue == "Zoomed to 100 percent")
    }

    @Test func voiceOverZoomStopsAtTheLargest() {
        for _ in 0..<20 { view.accessibilityIncrement() }
        #expect(view.accessibilityValue == "Zoomed to 500 percent")
    }

    @Test func voiceOverCannotMoveThePhotoPastItsEdge() throws {
        #expect(try perform("Move up") == false)
        #expect(try perform("Move down") == false)
        #expect(try perform("Move left"))
    }

    @Test func theChosenSquareSurvivesANewScreenSize() throws {
        view.accessibilityIncrement()
        view.frame = CGRect(x: 0, y: 0, width: 700, height: 600)
        view.circle = 320
        view.layoutIfNeeded()
        #expect(try #require(view.square).isClose(to: CGRect(x: 240, y: 40, width: 320, height: 320)))
    }
}

/// A photo with a red, green, blue and yellow quarter, from the top left across and down.
nonisolated enum TestPhoto {
    enum Color: CaseIterable {
        case red, green, blue, yellow

        var components: [CGFloat] {
            switch self {
            case .red: [1, 0, 0]
            case .green: [0, 1, 0]
            case .blue: [0, 0, 1]
            case .yellow: [1, 1, 0]
            }
        }
    }

    static func quadrants(_ size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            for (index, color) in Color.allCases.enumerated() {
                UIColor(red: color.components[0], green: color.components[1], blue: color.components[2], alpha: 1).setFill()
                context.fill(CGRect(
                    x: index % 2 == 0 ? 0 : size.width / 2,
                    y: index < 2 ? 0 : size.height / 2,
                    width: size.width / 2,
                    height: size.height / 2
                ))
            }
        }
    }

    static func jpeg(_ size: CGSize, orientation: Int) -> Data? {
        let data = NSMutableData()
        guard
            let image = quadrants(size).cgImage,
            let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

private extension UIImage {
    /// The colors near the four corners, from the top left across and down.
    var corners: [TestPhoto.Color] {
        [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)].compactMap { color(atX: $0.0, y: $0.1) }
    }

    private func color(atX x: CGFloat, y: CGFloat) -> TestPhoto.Color? {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard
            let cgImage,
            let context = CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        context.draw(cgImage, in: CGRect(x: -(width * x).rounded(), y: -(height * (1 - y)).rounded(), width: width, height: height))
        return TestPhoto.Color.allCases.min { distance(to: $0, pixel) < distance(to: $1, pixel) }
    }

    private func distance(to color: TestPhoto.Color, _ pixel: [UInt8]) -> CGFloat {
        zip(color.components, pixel).map { abs($0 * 255 - CGFloat($1)) }.reduce(0, +)
    }
}

private extension CGRect {
    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 0.01 && abs(minY - other.minY) < 0.01
            && abs(width - other.width) < 0.01 && abs(height - other.height) < 0.01
    }
}
