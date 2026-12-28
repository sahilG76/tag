import SwiftUI
import UIKit

extension View {
    /// Refreshes on pull like `refreshable(action:)`, showing the 3D zip tag instead of the system spinner.
    ///
    /// Put it on the scroll view itself. The system still owns the gesture, the threshold, its haptic, the scroll
    /// position and the accessibility action.
    /// - Parameter action: Loads the page again. The tag spins until it returns, and for one full turn at least.
    func tagRefreshable(action: @escaping @MainActor () async -> Void) -> some View {
        modifier(TagRefresh(action: action))
    }
}

private struct TagRefresh: ViewModifier {
    let action: @MainActor () async -> Void

    @State private var indicator = RefreshTagIndicator()

    func body(content: Content) -> some View {
        content
            .refreshable {
                AccessibilityNotification.Announcement("Refreshing").post()
                indicator.begin()
                await action()
                await indicator.finishTurn()
                indicator.end()
            }
            .background(RefreshControlFinder(indicator: indicator).accessibilityHidden(true))
    }
}

/// How large the tag is and how far it has turned for a distance pulled.
enum TagPull {
    /// How far the system lets a page be pulled before it refreshes, in points.
    static let threshold: CGFloat = 144

    /// How much of the page the system keeps open while it refreshes, in points.
    static let restingReveal: CGFloat = 60

    /// The most the tag can grow, as a share of its normal size.
    static let stretch: CGFloat = 0.6

    /// How far the tag turns for each point pulled, in radians.
    static let turnPerPoint = 2.5 * CGFloat.pi / 180

    /// The size while a pull hasn't been let go: nothing at rest, normal at the threshold, then ever slower growth.
    static func size(pulled reveal: CGFloat) -> CGFloat { size(reveal, normalAt: threshold) }

    /// The size once the page has settled open: normal there, smaller as it closes and larger as it is pulled again.
    static func size(settled reveal: CGFloat) -> CGFloat { size(reveal, normalAt: restingReveal) }

    private static func size(_ reveal: CGFloat, normalAt normal: CGFloat) -> CGFloat {
        guard reveal > normal else { return max(0, reveal) / normal }
        return 1 + stretch * (1 - exp(-(reveal - normal) / (normal * stretch)))
    }
}

/// Draws the tag inside the system's refresh control, whose own spinner it makes clear.
///
/// It follows the scroll view directly, so a pull never updates the SwiftUI page.
@MainActor private final class RefreshTagIndicator: NSObject {
    private enum Phase {
        /// The pull drives the tag, until it is let go past the threshold or closes again.
        case pulling
        /// The page is open and let go, and the tag turns by itself.
        case spinning
        /// The page was grabbed again while the tag turns. The finger adds to the turn.
        case heldAgain
        /// The refresh is over and the page closes on the turning tag.
        case closing
    }

    private static let height: CGFloat = 52

    private lazy var tag = ZipTagView(height: Self.height)
    private weak var scrollView: UIScrollView?
    private weak var control: UIRefreshControl?
    private var offsetObservation: NSKeyValueObservation?

    private var phase = Phase.pulling
    private var isRefreshing = false
    private var reveal: CGFloat = 0
    private var pullSpeed: CGFloat = 0
    private var lastMove: CFTimeInterval = 0
    private var releasedAt: ContinuousClock.Instant?
    private var release: CheckedContinuation<Void, Never>?

    private var isHeld: Bool {
        guard let state = scrollView?.panGestureRecognizer.state else { return false }
        return state == .began || state == .changed
    }

    func install(in control: UIRefreshControl, of scrollView: UIScrollView) {
        guard control !== self.control else { return }
        self.scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(follow))
        self.control = control
        self.scrollView = scrollView
        control.tintColor = .clear
        tag.isHidden = true
        control.addSubview(tag)
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(follow))
        offsetObservation = scrollView.observe(\.contentOffset) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        noteRelease()
    }

    func begin() {
        isRefreshing = true
        releasedAt = isHeld ? nil : .now
        follow()
    }

    /// Waits until the page has been let go and the tag has had time to turn once since.
    func finishTurn() async {
        if releasedAt == nil { await withCheckedContinuation { release = $0 } }
        let end = (releasedAt ?? .now) + .seconds(ZipTagView.turnDuration)
        await Task { try? await Task.sleep(until: end) }.value
    }

    func end() {
        isRefreshing = false
        follow()
    }

    @objc private func follow() {
        noteRelease()
        guard let control else { return }
        let newReveal = max(0, -control.frame.minY)
        guard newReveal > 0 || reveal > 0 || isRefreshing else { return }
        if reveal == 0, isHeld, !isRefreshing { startOver() }
        let moved = newReveal - reveal
        reveal = newReveal
        measureSpeed(moved)

        let previous = phase
        phase = nextPhase()
        tag.isHidden = reveal == 0
        if UIAccessibility.isReduceMotionEnabled {
            tag.center = CGPoint(x: control.bounds.midX, y: max(TagPull.restingReveal, reveal) / 2)
            tag.alpha = min(1, reveal / TagPull.restingReveal)
        } else {
            tag.center = CGPoint(x: control.bounds.midX, y: reveal / 2)
            tag.alpha = 1
            if isHeld || phase == .pulling { tag.angle += moved * TagPull.turnPerPoint }
            resize(from: previous)
        }
        if reveal == 0, !isRefreshing { startOverOnceClosed() }
    }

    /// Some pages report being closed for a moment before the system animates them shut, so this waits to be sure.
    private func startOverOnceClosed() {
        Task {
            try? await Task.sleep(for: .seconds(0.2))
            if reveal == 0, !isRefreshing { startOver() }
        }
    }

    private func startOver() {
        phase = .pulling
        tag.reset()
    }

    private func noteRelease() {
        guard isRefreshing, releasedAt == nil, !isHeld else { return }
        releasedAt = .now
        release?.resume()
        release = nil
    }

    private func measureSpeed(_ moved: CGFloat) {
        let now = CACurrentMediaTime()
        let elapsed = now - lastMove
        if elapsed > 0.1 {
            pullSpeed = 0
        } else if moved != 0 {
            pullSpeed += (moved / max(elapsed, 1.0 / 120) - pullSpeed) * 0.5
        }
        if moved != 0 { lastMove = now }
    }

    private func nextPhase() -> Phase {
        switch phase {
        case .pulling: isRefreshing && !isHeld ? .spinning : .pulling
        case .spinning, .heldAgain, .closing: isHeld ? .heldAgain : isRefreshing ? .spinning : .closing
        }
    }

    private func resize(from previous: Phase) {
        switch phase {
        case .pulling:
            tag.size = TagPull.size(pulled: reveal)
        case .spinning where previous != .spinning:
            tag.startSpinning(from: pullSpeed * TagPull.turnPerPoint)
            tag.spring(to: min(1, TagPull.size(settled: reveal)), speed: pullSpeed / TagPull.threshold)
        case .spinning:
            tag.size = min(1, TagPull.size(settled: reveal))
        case .heldAgain where previous == .spinning:
            tag.spring(to: TagPull.size(settled: reveal))
        case .heldAgain, .closing:
            tag.size = TagPull.size(settled: reveal)
        }
    }
}

/// Finds the refresh control SwiftUI made for the scroll view it sits behind.
private struct RefreshControlFinder: UIViewRepresentable {
    let indicator: RefreshTagIndicator

    func makeUIView(context: Context) -> Probe { Probe(indicator: indicator) }

    func updateUIView(_ probe: Probe, context: Context) { probe.setNeedsLayout() }

    final class Probe: UIView {
        private let indicator: RefreshTagIndicator

        init(indicator: RefreshTagIndicator) {
            self.indicator = indicator
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil else { return }
            let ancestors = sequence(first: self as UIView, next: \.superview)
            let scrollView = ancestors.lazy.compactMap { $0.refreshingScrollView() }.first
            guard let scrollView, let control = scrollView.refreshControl else { return }
            indicator.install(in: control, of: scrollView)
        }
    }
}

private extension UIView {
    func refreshingScrollView() -> UIScrollView? {
        if let scrollView = self as? UIScrollView, scrollView.refreshControl != nil { return scrollView }
        return subviews.lazy.compactMap { $0.refreshingScrollView() }.first
    }
}
