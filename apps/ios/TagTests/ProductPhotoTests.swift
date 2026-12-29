import CoreGraphics
import Testing
@testable import Tag

struct ProductPhotoTests {
    @Test func narrowPhotoLeavesRoomAtItsSides() {
        #expect(ExtendedProductPhoto.photoSize(aspectRatio: 0.5, in: CGSize(width: 400, height: 600)) == CGSize(width: 300, height: 600))
    }

    @Test func widePhotoLeavesRoomAboveAndBelow() {
        #expect(ExtendedProductPhoto.photoSize(aspectRatio: 2, in: CGSize(width: 400, height: 600)) == CGSize(width: 400, height: 200))
    }
}
