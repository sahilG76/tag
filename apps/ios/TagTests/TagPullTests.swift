import Foundation
import Testing

@testable import Tag

@Suite struct TagPullTests {
    @Test func restsAt44PointsAndGrowsTo166() {
        #expect(TagPull.height(pulled: 0) == 0)
        #expect(TagPull.height(settled: 0) == 0)
        #expect(TagPull.height(settled: TagPull.restingReveal) == 44)
        #expect(TagPull.height(pulled: TagPull.fullPull) == 166)
        #expect(TagPull.height(pulled: 600) == 166)
        #expect(TagPull.height(settled: 600) == 166)
    }

    @Test func growsBySameAmountForEveryPointPulled() {
        let heights = (0...Int(TagPull.fullPull)).map { TagPull.height(pulled: CGFloat($0)) }
        let steps = zip(heights.dropFirst(), heights).map(-)
        #expect(steps.allSatisfy { abs($0 - TagPull.growth) < 0.0001 })
    }

    @Test func growsAsFastWhenPulledAgain() {
        let growth = TagPull.height(settled: 121) - TagPull.height(settled: 120)
        #expect(abs(growth - TagPull.growth) < 0.0001)
    }

    @Test func alwaysFitsTheOpenSpace() {
        let reveals = (1...600).map { CGFloat($0) }
        #expect(reveals.allSatisfy { TagPull.height(pulled: $0) * ZipTagView.turningRoom < $0 })
        #expect(reveals.allSatisfy { TagPull.height(settled: $0) * ZipTagView.turningRoom < $0 })
    }
}
