import Foundation
import Testing

@testable import Tag

@Suite struct TagPullTests {
    @Test func reachesNormalSizeWhereThePageRefreshes() {
        #expect(TagPull.size(pulled: 0) == 0)
        #expect(TagPull.size(pulled: TagPull.threshold) == 1)
        #expect(TagPull.size(settled: TagPull.restingReveal) == 1)
    }

    @Test func growsWithEveryPointPulledUpToACap() {
        let sizes = (0...600).map { TagPull.size(pulled: CGFloat($0)) }
        let steps = zip(sizes.dropFirst(), sizes).map(-)
        #expect(steps.allSatisfy { $0 > 0 })
        #expect(sizes.allSatisfy { $0 < 1 + TagPull.stretch })
    }

    @Test func passesTheThresholdWithoutAStep() {
        let before = TagPull.size(pulled: TagPull.threshold) - TagPull.size(pulled: TagPull.threshold - 1)
        let after = TagPull.size(pulled: TagPull.threshold + 1) - TagPull.size(pulled: TagPull.threshold)
        #expect(abs(before - after) < 0.0002)
    }
}
