import DesignTokens
import SwiftUI

extension View {
    /// Floats a page's essential controls as Liquid Glass at the top right, while everything else scrolls up past them and
    /// the Dynamic Island to the top edge of the screen.
    ///
    /// At rest they line up with the page's first row, a ``TitleRow``, and a pull to refresh takes them along. Inside a
    /// `TabView` with ``slidingTabBar()``, the tab bar slides away as the page scrolls down and comes back once it scrolls up
    /// a little or reaches the top. It stays while VoiceOver or Switch Control is on.
    ///
    /// - Parameters:
    ///   - rowHeight: The height of the page's first row.
    ///   - controls: The controls, each a ``SwiftUI/View/glassControl(in:)``.
    func floatingControls(rowHeight: CGFloat = 44, @ViewBuilder _ controls: () -> some View) -> some View {
        modifier(FloatingControls(rowHeight: rowHeight, controls: controls()))
    }

    /// Runs a page with a system navigation bar edge to edge, like ``floatingControls(rowHeight:_:)`` with the bar's own buttons.
    func edgeToEdgePage() -> some View {
        modifier(FloatingControls(rowHeight: 0, controls: EmptyView()))
    }

    /// Floats a bar such as a search field over the top of a page that otherwise runs edge to edge.
    func floatingBar(@ViewBuilder _ bar: () -> some View) -> some View {
        edgeToEdgePage()
            .safeAreaInset(edge: .top, spacing: 0, content: bar)
    }

    /// Hands a control in the page over to its floating copy once it scrolls up to the floating controls, and back.
    ///
    /// Only one of the two is ever there to see, tap or read with VoiceOver.
    ///
    /// - Parameters:
    ///   - isFloating: Whether the floating copy has taken over.
    ///   - rowHeight: The height of the floating controls' row.
    func handsOver(to isFloating: Binding<Bool>, rowHeight: CGFloat = 0) -> some View {
        opacity(isFloating.wrappedValue ? 0 : 1)
            .allowsHitTesting(!isFloating.wrappedValue)
            .accessibilityHidden(isFloating.wrappedValue)
            .onGeometryChange(for: Bool.self) { $0.frame(in: .named(FloatingControlsSpace.name)).minY < rowHeight } action: { isUp in
                withAnimation(.snappy(duration: 0.25)) { isFloating.wrappedValue = isUp }
            }
    }

    /// Puts a control on Liquid Glass, dark enough for its light icon over any photo.
    func glassControl(in shape: some Shape) -> some View {
        glassEffect(.regular.tint(Theme.colors.ground.opacity(0.7)).interactive(), in: shape)
    }
}

/// The coordinates of a page with floating controls: 0 is the bottom of the status bar or the navigation bar.
private enum FloatingControlsSpace {
    nonisolated static let name = "floatingControls"
}

/// The first row of a page with ``SwiftUI/View/floatingControls(rowHeight:_:)``: its title, which scrolls away, beside room for the controls.
struct TitleRow<Title: View, Controls: View>: View {
    var height: CGFloat = 44
    @ViewBuilder let title: Title
    /// The same controls that float over the page, for their width.
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(spacing: Theme.Spacing.space3) {
            title
                .frame(maxWidth: .infinity, alignment: .leading)
            controls
                .hidden()
        }
        .frame(minHeight: height)
    }
}

/// Whether the tab bar is away for how a page has scrolled.
struct TabBarScroll: Equatable {
    /// How far a page scrolls down before the bar leaves, in points.
    static let leaveDistance: CGFloat = 24
    /// How far a page scrolls up before the bar comes back, in points.
    static let returnDistance: CGFloat = 12

    private(set) var isAway = false
    private var position: CGFloat = 0
    private var movedDown: CGFloat = 0
    private var movedUp: CGFloat = 0

    /// Follows the page to a new position.
    ///
    /// - Parameters:
    ///   - newPosition: How far the page has scrolled from its top. Stretching past either end isn't scrolling.
    ///   - byHand: Whether a finger moved the page. Only that sends the bar away.
    mutating func scroll(to newPosition: CGFloat, byHand: Bool) {
        let moved = newPosition - position
        position = newPosition
        if newPosition <= 0 {
            comeBack()
        } else if moved > 0 {
            movedUp = 0
            if byHand { movedDown += moved }
            if movedDown >= Self.leaveDistance { isAway = true }
        } else {
            movedUp -= moved
            if movedUp >= Self.returnDistance { comeBack() }
        }
    }

    /// Brings the bar back.
    mutating func comeBack() {
        isAway = false
        movedDown = 0
        movedUp = 0
    }
}

/// Follows a page's scrolling apart from the page, so only the controls and the tab bar redraw.
@MainActor @Observable private final class PageScroll {
    /// How far the page is pulled down past its top, in points.
    private(set) var pull: CGFloat = 0
    @ObservationIgnored var tabBar: TabBarSlide?
    @ObservationIgnored var keepsTabBar = false
    /// Where the page's top rests. A scroll view's own insets grow while it refreshes.
    @ObservationIgnored var safeAreaTop: CGFloat = 0
    @ObservationIgnored var byHand = false
    @ObservationIgnored private var tabBarScroll = TabBarScroll()

    func scroll(to position: CGFloat) {
        let newPull = max(0, -position)
        if newPull != pull { pull = newPull }
        tabBarScroll.scroll(to: position, byHand: byHand)
        syncTabBar()
    }

    func showTabBar() {
        tabBarScroll.comeBack()
        syncTabBar()
    }

    private func syncTabBar() {
        let isAway = tabBarScroll.isAway && !keepsTabBar
        if let tabBar, tabBar.isAway != isAway { tabBar.isAway = isAway }
    }
}

private struct FloatingControls<Controls: View>: ViewModifier {
    let rowHeight: CGFloat
    let controls: Controls

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(TabBarSlide.self) private var tabBar: TabBarSlide?
    @State private var page = PageScroll()

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(.named(FloatingControlsSpace.name))
            .onScrollPhaseChange { _, phase in page.byHand = phase == .interacting || phase == .decelerating }
            .onScrollGeometryChange(for: CGFloat.self) { page in
                let end = page.contentSize.height + page.contentInsets.bottom - page.bounds.height
                return min(page.contentOffset.y, max(end, -page.contentInsets.top))
            } action: { _, offset in
                page.scroll(to: offset + page.safeAreaTop)
            }
            .onGeometryChange(for: CGFloat.self, of: \.safeAreaInsets.top) { page.safeAreaTop = $0 }
            .scrollEdgeEffectHidden(true, for: .vertical)
            .statusBarFade()
            .overlay(alignment: .topTrailing) {
                PulledControls(page: page, controls: controls.frame(height: rowHeight))
            }
            .onChange(of: voiceOver || switchControl, initial: true) { _, keeps in
                page.keepsTabBar = keeps
                page.showTabBar()
            }
            .onAppear {
                page.tabBar = tabBar
                page.showTabBar()
            }
            .onDisappear { page.showTabBar() }
    }
}

private struct PulledControls<Controls: View>: View {
    let page: PageScroll
    let controls: Controls

    var body: some View {
        GlassEffectContainer { controls }
            .padding(.trailing, Theme.Spacing.space4)
            .offset(y: page.pull)
    }
}
