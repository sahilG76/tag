import SwiftUI
import UIKit

extension View {
    /// Lets this `TabView`'s tab bar slide away as a page with ``SwiftUI/View/floatingControls(rowHeight:_:)`` scrolls down.
    ///
    /// Only the bar moves: the safe area stays, so pages never jump, and taps reach the cards where the bar was.
    func slidingTabBar() -> some View {
        modifier(SlidingTabBar())
    }
}

/// Whether the tab bar is away, set by the page in front.
@MainActor @Observable final class TabBarSlide {
    var isAway = false
}

private struct SlidingTabBar: ViewModifier {
    @State private var slide = TabBarSlide()

    func body(content: Content) -> some View {
        content
            .environment(slide)
            .background { TabBarMover(isAway: slide.isAway).accessibilityHidden(true) }
    }
}

private struct TabBarMover: UIViewRepresentable {
    let isAway: Bool

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) { probe.isAway = isAway }

    final class Probe: UIView {
        var isAway = false {
            didSet { move() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
            Task { move() }
        }

        private func move() {
            guard let bar = window?.rootViewController?.firstTabBar else { return }
            bar.overrideUserInterfaceStyle = .dark
            let transform = isAway ? CGAffineTransform(translationX: 0, y: bar.bounds.height) : .identity
            guard bar.transform != transform else { return }
            UIView.animate(springDuration: 0.25, bounce: 0) { bar.transform = transform }
        }
    }
}

private extension UIViewController {
    var firstTabBar: UITabBar? {
        if let tabs = self as? UITabBarController { return tabs.tabBar }
        return children.lazy.compactMap(\.firstTabBar).first
    }
}
