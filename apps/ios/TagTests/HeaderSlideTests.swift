import CoreGraphics
import Testing
@testable import Tag

struct HeaderSlideTests {
    private func slide(_ positions: CGFloat..., byHand: Bool = true) -> HeaderSlide {
        var slide = HeaderSlide()
        for position in positions { slide.scroll(to: position, headerHeight: 60, byHand: byHand) }
        return slide
    }

    @Test func slidesAwayWithThePageUpToItsHeight() {
        #expect(slide(20).hidden == 20)
        #expect(slide(20, 500).hidden == 60)
    }

    @Test func staysWhenThePageMovesByItself() {
        #expect(slide(500, byHand: false).hidden == 0)
    }

    @Test func comesBackAfterScrollingUpALittle() {
        #expect(slide(500, 495).hidden == 60)
        #expect(slide(500, 495, 488).hidden == 0)
    }

    @Test func scrollingDownAgainStartsTheWayBackOver() {
        #expect(slide(500, 492, 510, 502).hidden == 60)
    }

    @Test func showsAtTheTopAndWhilePulledToRefresh() {
        #expect(slide(8, 0).hidden == 0)
        #expect(slide(-80, -40).hidden == 0)
    }

    @Test func settlesToTheNearerEnd() {
        var barely = slide(20)
        barely.settle(headerHeight: 60)
        #expect(barely.hidden == 0)
        var mostly = slide(40)
        mostly.settle(headerHeight: 60)
        #expect(mostly.hidden == 60)
    }
}
