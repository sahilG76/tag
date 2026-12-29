import Testing
@testable import Tag

@MainActor struct TestBadgeTests {
    @Test(arguments: [47.0, 59, 62, 68]) func sitsInTheGapUnderACutout(safeAreaTop: Double) {
        #expect(TestBadge.offset(safeAreaTop: safeAreaTop) + 44 == 2)
    }

    @Test func sitsBelowAPlainStatusBar() {
        #expect(TestBadge.offset(safeAreaTop: 20) + 44 == 16)
    }
}
