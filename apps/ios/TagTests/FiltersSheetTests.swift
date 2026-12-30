import SwiftUI
import Testing
import UIKit
@testable import Tag

@MainActor
struct FiltersSheetTests {
    private struct NoSearch: SearchBackend {
        func search(_ query: String, filters: SearchFilters, after cursor: String?) async throws -> SearchPage {
            throw CancellationError()
        }

        func count(_ query: String, narrowing: SearchFilters.Narrowing) async throws -> Int { 0 }

        func suggestions() async throws -> [String] { [] }
    }

    @Test func theFiltersChipOpensAtTheTop() async throws {
        let scroll = try await opened(at: .sort)

        #expect(scroll.contentOffset.y <= -scroll.adjustedContentInset.top)
    }

    @Test func eachChipOpensFurtherDownThanTheOneBefore() async throws {
        let sort = try await opened(at: .sort).contentOffset.y
        let department = try await opened(at: .department).contentOffset.y
        let color = try await opened(at: .color).contentOffset.y

        #expect(sort < department)
        #expect(department < color)
    }

    @Test func thePriceChipOpensWithPriceInView() async throws {
        let scroll = try await opened(at: .price)
        let visibleBottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom

        #expect(visibleBottom >= scroll.contentSize.height - 1)
    }

    /// The sheet's scroll view, half a second after opening on a screen as short as iPhone SE's.
    private func opened(at section: FilterSection) async throws -> UIScrollView {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 600)
        window.rootViewController = UIHostingController(
            rootView: FiltersSheet(
                filters: .constant(SearchFilters()),
                section: section,
                count: FilterCount(query: "linen", known: nil, backend: NoSearch())
            )
        )
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        return try #require(scrollView(in: window))
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        view as? UIScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
