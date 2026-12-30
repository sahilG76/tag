import Testing
import UIKit

@testable import Tag

@MainActor @Suite struct RefreshTagIndicatorTests {
    private let window: UIWindow
    private let scrollView: UIScrollView
    private let indicator = RefreshTagIndicator()

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        scrollView = UIScrollView(frame: window.bounds)
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentSize = CGSize(width: window.bounds.width, height: 2000)
        let control = UIRefreshControl()
        scrollView.refreshControl = control
        window.addSubview(scrollView)
        window.isHidden = false
        window.layoutIfNeeded()
        indicator.install(in: control, of: scrollView)
    }

    @Test(arguments: [10, 34, 60, 120] as [CGFloat])
    func closesAPageTheSystemLeftOpen(reveal: CGFloat) async throws {
        indicator.begin()
        scrollView.contentOffset.y = -reveal
        indicator.end()
        for _ in 0..<40 where scrollView.contentOffset.y != 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(scrollView.contentOffset.y == 0)
    }

    @Test func leavesAPageThatWasScrolledDownWhereItIs() async throws {
        indicator.begin()
        scrollView.contentOffset.y = 300
        indicator.end()
        try await Task.sleep(for: .milliseconds(500))
        #expect(scrollView.contentOffset.y == 300)
    }
}
