import DesignTokens
import SwiftUI

extension View {
    /// Floats a page's essential controls as Liquid Glass at the top right, while everything else scrolls up past them and
    /// the Dynamic Island to the top edge of the screen.
    ///
    /// At rest they line up with the page's first row, a ``TitleRow``, and a pull to refresh takes them along.
    ///
    /// - Parameter controls: The controls, each a ``SwiftUI/View/glassControl(in:)``.
    func floatingControls(@ViewBuilder _ controls: () -> some View) -> some View {
        modifier(FloatingControls(hasTabBar: true, controls: controls()))
    }

    /// Runs a page with a system navigation bar edge to edge, like ``floatingControls(_:)`` with the bar's own buttons.
    ///
    /// - Parameter hasTabBar: Whether the tab bar shows on this page.
    func edgeToEdgePage(hasTabBar: Bool = true) -> some View {
        modifier(FloatingControls(hasTabBar: hasTabBar, controls: EmptyView()))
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

/// The first row of every page with ``SwiftUI/View/floatingControls(_:)``, which its title and controls are centered in.
enum ControlsRow {
    /// Tall enough for Profile's photo.
    static let height: CGFloat = 56
}

/// The coordinates of a page with floating controls: 0 is the bottom of the status bar or the navigation bar.
private enum FloatingControlsSpace {
    nonisolated static let name = "floatingControls"
}

/// The first row of a page with ``SwiftUI/View/floatingControls(_:)``: its title, which scrolls away, beside room for the controls, or below it at the accessibility text sizes.
struct TitleRow<Title: View, Controls: View>: View {
    @ViewBuilder let title: Title
    /// The same controls that float over the page, for their width.
    @ViewBuilder let controls: Controls

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        if textSize.isAccessibilitySize {
            title
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, ControlsRow.height + Theme.Spacing.space2)
        } else {
            HStack(spacing: Theme.Spacing.space3) {
                title
                    .frame(maxWidth: .infinity, alignment: .leading)
                controls
                    .hidden()
            }
            .frame(minHeight: ControlsRow.height)
        }
    }
}

/// Follows how far a page is pulled apart from the page, so only the controls redraw.
@MainActor @Observable private final class PagePull {
    /// How far the page is pulled down past its top, in points.
    private(set) var distance: CGFloat = 0
    /// Where the page's top rests. A scroll view's own insets grow while it refreshes.
    @ObservationIgnored var safeAreaTop: CGFloat = 0

    func scroll(to offset: CGFloat) {
        let newDistance = max(0, -(offset + safeAreaTop))
        if newDistance != distance { distance = newDistance }
    }
}

private struct FloatingControls<Controls: View>: ViewModifier {
    let hasTabBar: Bool
    let controls: Controls

    @State private var pull = PagePull()

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(.named(FloatingControlsSpace.name))
            .onScrollGeometryChange(for: CGFloat.self, of: \.contentOffset.y) { pull.scroll(to: $1) }
            .onGeometryChange(for: CGFloat.self, of: \.safeAreaInsets.top) { pull.safeAreaTop = $0 }
            .scrollEdgeEffectHidden(true, for: .top)
            .statusBarFade()
            .overlay(alignment: .topTrailing) {
                PulledControls(pull: pull, controls: controls.frame(height: ControlsRow.height))
            }
            .toolbarVisibility(hasTabBar ? .automatic : .hidden, for: .tabBar)
    }
}

private struct PulledControls<Controls: View>: View {
    let pull: PagePull
    let controls: Controls

    var body: some View {
        GlassEffectContainer { controls }
            .padding(.trailing, Theme.Spacing.space4)
            .offset(y: pull.distance)
    }
}
