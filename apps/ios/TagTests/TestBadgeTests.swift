import Testing
@testable import Tag

@MainActor struct TestBadgeTests {
    @Test(arguments: [47.0, 59, 62, 68]) func sitsInTheGapUnderACutout(safeAreaTop: Double) {
        #expect(TestBadge.bottom(safeAreaTop: safeAreaTop) == 4)
    }

    @Test func sitsInsideAPlainStatusBar() {
        #expect(TestBadge.bottom(safeAreaTop: 20) == -3)
    }
}
