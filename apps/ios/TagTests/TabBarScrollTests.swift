import CoreGraphics
import Testing
@testable import Tag

struct TabBarScrollTests {
    private func isAway(after positions: CGFloat..., byHand: Bool = true) -> Bool {
        var scroll = TabBarScroll()
        for position in positions { scroll.scroll(to: position, byHand: byHand) }
        return scroll.isAway
    }

    @Test func leavesOnceThePageScrollsDown() {
        #expect(!isAway(after: 20))
        #expect(isAway(after: 20, 30))
    }

    @Test func staysWhenThePageMovesByItself() {
        #expect(!isAway(after: 500, byHand: false))
    }

    @Test func comesBackAfterScrollingUpALittle() {
        #expect(isAway(after: 500, 495))
        #expect(!isAway(after: 500, 495, 488))
    }

    @Test func scrollingDownAgainStartsTheWayBackOver() {
        #expect(isAway(after: 500, 492, 510, 502))
    }

    @Test func comesBackAtTheTopAndStaysWhilePulledToRefresh() {
        #expect(!isAway(after: 500, 0))
        #expect(!isAway(after: -80, -40))
    }
}
