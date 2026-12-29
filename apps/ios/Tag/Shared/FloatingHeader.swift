import DesignTokens
import SwiftUI

extension View {
    /// Floats a header over a scrolling page, which runs behind it up to the top edge of the screen.
    ///
    /// The header slides away as the page scrolls down and comes back once it scrolls up a little or reaches the top. Inside
    /// a `TabView` with ``slidingTabBar()``, the tab bar goes and comes back with it.
    /// It stays put while VoiceOver or Switch Control is on.
    ///
    /// - Parameter header: The page's title and controls.
    func floatingHeader(@ViewBuilder _ header: () -> some View) -> some View {
        modifier(FloatingHeader(header: header()))
    }
}

/// How far a floating header has slid away for a page's scroll position.
struct HeaderSlide: Equatable {
    /// How far a page scrolls up before its header comes back, in points.
    static let returnDistance: CGFloat = 12

    /// How much of the header is out of view, in points.
    private(set) var hidden: CGFloat = 0
    private var position: CGFloat = 0
    private var movedUp: CGFloat = 0

    /// Follows the page to a new position.
    ///
    /// - Parameters:
    ///   - newPosition: How far the page has scrolled from its top. Stretching past either end isn't scrolling.
    ///   - headerHeight: The header's full height.
    ///   - byHand: Whether a finger moved the page. Only that slides the header away.
    mutating func scroll(to newPosition: CGFloat, headerHeight: CGFloat, byHand: Bool) {
        let moved = newPosition - position
        position = newPosition
        if newPosition <= 0 {
            show()
        } else if moved > 0 {
            movedUp = 0
            if byHand { hidden = min(headerHeight, hidden + moved) }
        } else {
            movedUp -= moved
            if movedUp >= Self.returnDistance { show() }
        }
    }

    /// Finishes a slide the page stopped partway through, to whichever end is nearer.
    mutating func settle(headerHeight: CGFloat) {
        if isAway(headerHeight: headerHeight) { hidden = headerHeight } else { show() }
    }

    /// Whether more than half of the header is out of view.
    func isAway(headerHeight: CGFloat) -> Bool {
        hidden > headerHeight / 2
    }

    /// Brings the whole header back.
    mutating func show() {
        hidden = 0
        movedUp = 0
    }
}

/// Holds the slide apart from the page, so scrolling redraws only the header.
@MainActor @Observable private final class HeaderSlideModel {
    private(set) var slide = HeaderSlide()
    /// How dark the fade behind the header is: clear at the top of the page, full once photos run behind it.
    private(set) var fade: CGFloat = 0
    @ObservationIgnored var height: CGFloat = 0
    @ObservationIgnored var staysPut = false
    @ObservationIgnored private var byHand = false

    func scroll(to position: CGFloat) {
        let newFade = min(1, max(0, position / Theme.Spacing.space4))
        if newFade != fade { fade = newFade }
        guard !staysPut else { return }
        var next = slide
        next.scroll(to: position, headerHeight: height, byHand: byHand)
        apply(next)
    }

    func change(to phase: ScrollPhase) {
        byHand = phase == .interacting || phase == .decelerating
        guard phase == .idle else { return }
        var next = slide
        next.settle(headerHeight: height)
        apply(next)
    }

    var isAway: Bool { slide.isAway(headerHeight: height) }

    func show() {
        var next = slide
        next.show()
        apply(next)
    }

    private func apply(_ next: HeaderSlide) {
        guard next != slide else { return }
        if next.hidden < slide.hidden || !byHand {
            withAnimation(.snappy(duration: 0.25)) { slide = next }
        } else {
            slide = next
        }
    }
}

private struct FloatingHeader<Header: View>: ViewModifier {
    let header: Header

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(TabBarSlide.self) private var tabBar: TabBarSlide?
    @State private var model = HeaderSlideModel()

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onScrollPhaseChange { _, phase in model.change(to: phase) }
            .onScrollGeometryChange(for: CGFloat.self) { page in
                let end = page.contentSize.height + page.contentInsets.bottom - page.containerSize.height
                return min(page.contentOffset.y, end) + page.contentInsets.top
            } action: { _, position in
                model.scroll(to: position)
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .statusBarFade()
            .safeAreaInset(edge: .top, spacing: 0) { SlidingHeader(model: model, tabBar: tabBar, header: header) }
            .onAppear {
                model.show()
                tabBar?.isAway = false
            }
            .onDisappear { tabBar?.isAway = false }
            .onChange(of: voiceOver || switchControl, initial: true) { _, staysPut in
                model.staysPut = staysPut
                if staysPut { model.show() }
            }
    }
}

private struct SlidingHeader<Header: View>: View {
    let model: HeaderSlideModel
    let tabBar: TabBarSlide?
    let header: Header

    var body: some View {
        let hidden = model.slide.hidden
        header
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { model.height = $0 }
            .background { HeaderFade().opacity(model.fade) }
            .opacity(1 - hidden / max(model.height, 1))
            .offset(y: -hidden)
            .allowsHitTesting(hidden == 0)
            .onChange(of: model.isAway) { _, isAway in tabBar?.isAway = isAway }
    }
}

/// Keeps a header readable over any photo: even down to the header's last line, then soft.
///
/// The system's own scroll edge effect is lighter, and turns light over light photos under the app's light text.
private struct HeaderFade: View {
    /// Dark enough for muted text to reach 5.2:1 over a white photo.
    private static let color = Theme.colors.ground.opacity(0.86)

    var body: some View {
        VStack(spacing: 0) {
            Self.color.ignoresSafeArea(edges: .top)
            LinearGradient(colors: [Self.color, Theme.colors.ground.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: Theme.Spacing.space6)
        }
        .padding(.bottom, -Theme.Spacing.space6)
        .allowsHitTesting(false)
    }
}
