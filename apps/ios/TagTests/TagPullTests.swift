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

@Suite struct TurnSpringTests {
    private static let frame = 1.0 / 120

    @Test func smoothsUnevenPulls() {
        var spring = TurnSpring(restingAt: 0)
        var turns: [CGFloat] = []
        for step in 0..<120 {
            if step.isMultiple(of: 2) { spring.pull(by: 0.1) }
            let before = spring.angle
            spring.advance(by: Self.frame)
            turns.append(spring.angle - before)
        }
        let steady = turns.suffix(60)
        #expect(steady.allSatisfy { abs($0 - 0.05) < 0.005 })
    }

    @Test func bouncesOncePastThePullThenSettlesOnIt() {
        var spring = TurnSpring(restingAt: 0)
        spring.pull(by: 1)
        var angles: [CGFloat] = []
        for _ in 0..<120 {
            spring.advance(by: Self.frame)
            angles.append(spring.angle)
        }
        #expect((1.05...1.15).contains(angles.max() ?? 0))
        #expect(spring.angle == 1)
        #expect(spring.isSettled)
    }

    @Test func turnsTheSameAtAnyFrameRate() {
        var fast = TurnSpring(restingAt: 0), slow = fast
        fast.pull(by: 1)
        slow.pull(by: 1)
        for _ in 0..<12 { fast.advance(by: Self.frame) }
        for _ in 0..<6 { slow.advance(by: 2 * Self.frame) }
        #expect(abs(fast.angle - slow.angle) < 0.0001)
        #expect(abs(fast.speed - slow.speed) < 0.001)
    }
}
