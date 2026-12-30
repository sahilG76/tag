import SwiftUI
import Testing
import UIKit
@testable import Tag

@MainActor
struct SecondTabTapTests {
    @Test func scrollsAPageToItsTop() async throws {
        let page = try await TabPage()
        page.scrollView.contentOffset.y = 600

        page.tapTabAgain()

        try await page.wait { page.scrollView.contentOffset.y == page.top }
        #expect(page.refreshes.count == 0)
    }

    @Test func doesNothingAtTheTop() async throws {
        let page = try await TabPage()

        page.tapTabAgain()

        try await Task.sleep(for: .milliseconds(500))
        #expect(page.scrollView.contentOffset.y == page.top)
        #expect(page.refreshes.count == 0)
    }

    @Test func goesBackToTheFirstPageWhereItWas() async throws {
        let page = try await TabPage()
        page.scrollView.contentOffset.y = 600
        page.route.path = [1]
        try await page.wait { page.navigation?.viewControllers.count == 2 && page.navigation?.transitionCoordinator == nil }

        page.tapTabAgain()

        try await page.wait { page.route.path.isEmpty && page.navigation?.transitionCoordinator == nil }
        #expect(page.scrollView.contentOffset.y == 600)
    }
}

@MainActor @Observable private final class PageRoute {
    var path: [Int] = []
}

@MainActor private final class RefreshCount {
    var count = 0
}

private struct TestTabs: View {
    @Bindable var route: PageRoute
    let refreshes: RefreshCount

    var body: some View {
        TabView {
            Tab("Page", systemImage: "circle") {
                NavigationStack(path: $route.path) {
                    ScrollView { Color.gray.frame(height: 4000) }
                        .tagRefreshable { refreshes.count += 1 }
                        .floatingControls { Text("Control") }
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(for: Int.self) { Text("Page \($0)") }
                }
            }
            Tab("Other", systemImage: "square") { Text("Other") }
        }
    }
}

/// A page with the app's pull to refresh and floating controls, in a tab on screen.
@MainActor private final class TabPage {
    struct TimedOut: Error {}

    let route = PageRoute()
    let refreshes = RefreshCount()
    let top: CGFloat
    let scrollView: UIScrollView
    private let window: UIWindow
    private let tabs: UITabBarController

    var navigation: UINavigationController? { Self.find(UINavigationController.self, in: tabs) }

    init() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TestTabs(route: route, refreshes: refreshes))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Self.wait { [window] in window.firstScrollView != nil }
        try await Task.sleep(for: .milliseconds(500))
        scrollView = try #require(window.firstScrollView)
        tabs = try #require(Self.find(UITabBarController.self, in: host))
        top = -scrollView.adjustedContentInset.top
    }

    func tapTabAgain() {
        tabs.tabBar.selectedButton?.sendActions(for: .touchUpInside)
    }

    func wait(until isDone: () -> Bool) async throws {
        try await Self.wait(until: isDone)
    }

    private static func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<100 {
            if isDone() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TimedOut()
    }

    private static func find<Controller: UIViewController>(_ type: Controller.Type, in controller: UIViewController) -> Controller? {
        controller as? Controller ?? controller.children.lazy.compactMap { find(type, in: $0) }.first
    }
}

private extension UIView {
    var selectedButton: UIControl? {
        if let control = self as? UIControl, control.isSelected { return control }
        return subviews.lazy.compactMap(\.selectedButton).first
    }

    var firstScrollView: UIScrollView? {
        self as? UIScrollView ?? subviews.lazy.compactMap(\.firstScrollView).first
    }
}
