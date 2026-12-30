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
            .overlay(RefreshControlFinder(indicator: indicator).allowsHitTesting(false).accessibilityHidden(true))
    }
}

/// How tall the tag is and how far it has turned for a distance pulled.
enum TagPull {
    /// How much of the page the system keeps open while it refreshes, in points.
    static let restingReveal: CGFloat = 60

    /// How tall the tag stands while the page rests open, in points.
    static let restingHeight: CGFloat = 44

    /// The tallest a pull makes the tag, in points.
    static let largestHeight: CGFloat = 166

    /// How far a pull moves the page for the tag to be at its largest, in points. A thumb gets this far on every iPhone.
    static let fullPull: CGFloat = 190

    /// How many points the tag grows for each point the page moves. Small enough for the turning tag to always fit the open space.
    static let growth = largestHeight / fullPull

    /// How far the tag turns for each point pulled, in radians.
    static let turnPerPoint = 2.1 * CGFloat.pi / 180

    /// The height while a pull hasn't been let go: nothing at rest, then in proportion to the pull up to the largest.
    static func height(pulled reveal: CGFloat) -> CGFloat {
        min(largestHeight, max(0, reveal) * growth)
    }

    /// The height once the page has settled open: resting there, smaller as it closes, and growing as a pull does when
    /// it is pulled again.
    static func height(settled reveal: CGFloat) -> CGFloat {
        guard reveal > restingReveal else { return max(0, reveal) / restingReveal * restingHeight }
        return min(largestHeight, restingHeight + (reveal - restingReveal) * growth)
    }
}

/// Turns the tag after the pull on a spring, so the page's uneven steps never show in the turn and it settles with a
/// small bounce when the finger stops.
struct TurnSpring {
    private static let frequency = 2 * CGFloat.pi / 0.28
    private static let damping: CGFloat = 0.6

    /// How far the tag is turned, in radians.
    private(set) var angle: CGFloat
    /// Where the pull has turned the tag to, in radians.
    private(set) var target: CGFloat
    /// How fast the tag is turning, in radians per second.
    private(set) var speed: CGFloat = 0

    /// Whether the tag has stopped where the pull turned it to.
    var isSettled: Bool { angle == target && speed == 0 }

    /// Creates a spring at rest.
    /// - Parameter angle: How far the tag is turned, in radians.
    init(restingAt angle: CGFloat) {
        self.angle = angle
        target = angle
    }

    /// Turns the target, which the tag then follows.
    /// - Parameter turn: How much further to turn, in radians.
    mutating func pull(by turn: CGFloat) { target += turn }

    /// Moves the tag on in time. The same time gives the same turn at any frame rate.
    /// - Parameter elapsed: How much time has passed, in seconds.
    mutating func advance(by elapsed: CFTimeInterval) {
        let decay = Self.damping * Self.frequency
        let swing = Self.frequency * (1 - Self.damping * Self.damping).squareRoot()
        let time = CGFloat(elapsed)
        let fade = exp(-decay * time), cosine = cos(swing * time), sine = sin(swing * time)
        let offset = angle - target
        let newOffset = fade * (offset * cosine + (speed + decay * offset) / swing * sine)
        speed = fade * (speed * cosine - (decay * speed + Self.frequency * Self.frequency * offset) / swing * sine)
        angle = target + newOffset
        if abs(newOffset) < 0.001, abs(speed) < 0.01 { self = TurnSpring(restingAt: target) }
    }
}

/// Draws the tag inside the system's refresh control, whose own spinner it makes clear.
///
/// It follows the scroll view directly, so a pull never updates the SwiftUI page.
@MainActor final class RefreshTagIndicator: NSObject {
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

    private lazy var tag = ZipTagView(tallest: TagPull.largestHeight)
    private(set) weak var scrollView: UIScrollView?
    private weak var control: UIRefreshControl?
    private var offsetObservation: NSKeyValueObservation?

    private var phase = Phase.pulling
    private var isRefreshing = false
    private var reveal: CGFloat = 0
    private var turn = TurnSpring(restingAt: ZipTagView.restingAngle)
    private var turnLink: CADisplayLink?
    private var turnedUntil: CFTimeInterval = 0
    private var releasedAt: ContinuousClock.Instant?
    private var release: CheckedContinuation<Void, Never>?

    private var isHeld: Bool {
        guard let state = scrollView?.panGestureRecognizer.state else { return false }
        return state == .began || state == .changed
    }

    /// Follows a page's pulls and draws the tag in its refresh control.
    /// - Parameters:
    ///   - control: The refresh control the tag shows in.
    ///   - scrollView: The page the control belongs to.
    func install(in control: UIRefreshControl, of scrollView: UIScrollView) {
        guard control !== self.control else { return }
        self.scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(touchChanged))
        self.control = control
        self.scrollView = scrollView
        control.tintColor = .clear
        tag.isHidden = true
        control.addSubview(tag)
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(touchChanged))
        offsetObservation = scrollView.observe(\.contentOffset) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        noteRelease()
    }

    /// Starts turning the tag by itself once the page is let go.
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

    /// Ends the refresh and closes the page.
    ///
    /// iOS leaves a page open when a drag that started the refresh ends partway back up, so this always closes it. A
    /// page still under the finger closes by itself when it is let go.
    func end() {
        isRefreshing = false
        follow()
        guard let scrollView, let control, !isHeld else { return }
        control.endRefreshing()
        let top = CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top)
        if scrollView.contentOffset.y < top.y { scrollView.setContentOffset(top, animated: true) }
    }

    /// The page's own movement drives the tag. The touch matters only when the finger lands or lifts.
    @objc private func touchChanged(_ pan: UIPanGestureRecognizer) {
        if pan.state != .changed { follow() }
    }

    private func follow() {
        noteRelease()
        guard let control else { return }
        let newReveal = max(0, -control.frame.minY)
        guard newReveal > 0 || reveal > 0 || isRefreshing else { return }
        if reveal == 0, isHeld, !isRefreshing { startOver() }
        let moved = newReveal - reveal
        reveal = newReveal

        let previous = phase
        phase = nextPhase()
        tag.isHidden = reveal == 0
        if UIAccessibility.isReduceMotionEnabled {
            tag.center = CGPoint(x: control.bounds.midX, y: max(TagPull.restingReveal, reveal) / 2)
            tag.alpha = min(1, reveal / TagPull.restingReveal)
            tag.height = TagPull.restingHeight
        } else {
            tag.center = CGPoint(x: control.bounds.midX, y: reveal / 2)
            tag.alpha = 1
            if isHeld || phase == .pulling { pullTurn(by: moved * TagPull.turnPerPoint) }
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
        settleTurn(at: tag.angle)
    }

    private func pullTurn(by angle: CGFloat) {
        guard angle != 0 else { return }
        turn.pull(by: angle)
        guard turnLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(advanceTurn))
        link.preferredFrameRateRange = ZipTagView.frameRate
        link.add(to: .main, forMode: .common)
        turnLink = link
        turnedUntil = CACurrentMediaTime()
    }

    @objc private func advanceTurn(_ link: CADisplayLink) {
        turn.advance(by: max(0, link.targetTimestamp - turnedUntil))
        turnedUntil = link.targetTimestamp
        tag.angle = turn.angle
        if turn.isSettled { settleTurn(at: turn.angle) }
    }

    private func settleTurn(at angle: CGFloat) {
        turn = TurnSpring(restingAt: angle)
        turnLink?.invalidate()
        turnLink = nil
    }

    private func noteRelease() {
        guard isRefreshing, releasedAt == nil, !isHeld else { return }
        releasedAt = .now
        release?.resume()
        release = nil
    }

    private func nextPhase() -> Phase {
        switch phase {
        case .pulling: isRefreshing && !isHeld ? .spinning : .pulling
        case .spinning, .heldAgain, .closing: isHeld ? .heldAgain : isRefreshing ? .spinning : .closing
        }
    }

    private func resize(from previous: Phase) {
        let settled = TagPull.height(settled: reveal)
        let letGo = min(TagPull.restingHeight, settled)
        switch phase {
        case .pulling:
            tag.height = TagPull.height(pulled: reveal)
        case .spinning where previous != .spinning:
            if !tag.isSpinning {
                tag.startSpinning(from: turn.speed)
                settleTurn(at: tag.angle)
            }
            tag.spring(to: letGo)
        case .closing where previous == .heldAgain:
            tag.spring(to: letGo)
        case .spinning, .closing:
            tag.height = letGo
        case .heldAgain where previous != .heldAgain:
            tag.spring(to: settled)
        case .heldAgain:
            tag.height = settled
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

        /// Looks for the refresh control only until it is found. A page being pushed or closed has none for a moment,
        /// and looking for it then would search every view on screen in the middle of the animation.
        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil else { return }
            if let scrollView = indicator.scrollView, scrollView.window != nil {
                if let control = scrollView.refreshControl { indicator.install(in: control, of: scrollView) }
                return
            }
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
