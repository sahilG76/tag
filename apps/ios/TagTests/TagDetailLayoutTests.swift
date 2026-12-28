import CoreGraphics
import Testing
@testable import Tag

struct TagDetailLayoutTests {
    @Test func tallPhotoShrinksToLeaveRoomBelow() {
        let height = TagDetailLayout.photoHeight(width: 375, aspectRatio: 2.0 / 3, visibleHeight: 600, reservedHeight: 200)
        #expect(height == 400)
    }

    @Test func photoThatAlreadyFitsKeepsItsFullWidthHeight() {
        let height = TagDetailLayout.photoHeight(width: 400, aspectRatio: 1, visibleHeight: 800, reservedHeight: 200)
        #expect(height == 400)
    }

    @Test func longTextNeverTakesMoreThanHalfFromThePhoto() {
        let height = TagDetailLayout.photoHeight(width: 375, aspectRatio: 0.5, visibleHeight: 600, reservedHeight: 900)
        #expect(height == 300)
    }
}
