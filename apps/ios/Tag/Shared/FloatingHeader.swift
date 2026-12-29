import DesignTokens
import SwiftUI

extension View {
    /// Floats a header over a scrolling page, which runs behind it up to the top edge of the screen.
    ///
    /// The header slides away as the page scrolls down and comes back once it scrolls up a little or reaches the top.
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
        hidden = hidden > headerHeight / 2 ? headerHeight : 0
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
    @ObservationIgnored var height: CGFloat = 0
    @ObservationIgnored var staysPut = false
    @ObservationIgnored private var byHand = false

    func scroll(to position: CGFloat) {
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
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaBar(edge: .top, spacing: 0) { SlidingHeader(model: model, header: header) }
            .onChange(of: voiceOver || switchControl, initial: true) { _, staysPut in
                model.staysPut = staysPut
                if staysPut { model.show() }
            }
    }
}

private struct SlidingHeader<Header: View>: View {
    let model: HeaderSlideModel
    let header: Header

    var body: some View {
        let hidden = model.slide.hidden
        header
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { model.height = $0 }
            .opacity(1 - hidden / max(model.height, 1))
            .offset(y: -hidden)
            .allowsHitTesting(hidden == 0)
    }
}
