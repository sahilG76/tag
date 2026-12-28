import SwiftUI

/// Stacks Tag detail's photo, summary and facts, sizing the photo so the summary and the first row of facts show on opening.
///
/// It takes exactly three views, in that order. The photo is offered the full width and centers itself in it.
struct TagDetailLayout: Layout {
    /// The height from the top of the screen to the bottom bar.
    let visibleHeight: CGFloat
    /// The photo's width divided by its height.
    let photoAspectRatio: CGFloat
    /// The height to keep visible for the first row of facts, with the space around it.
    let firstFactsRowHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: heights(of: subviews, width: width).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, height) in zip(subviews, heights(of: subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
    }

    /// The photo's height: its full-width height, or less to leave room below it, but at least half the visible height.
    ///
    /// - Parameters:
    ///   - width: The width of the screen.
    ///   - aspectRatio: The photo's width divided by its height.
    ///   - visibleHeight: The height from the top of the screen to the bottom bar.
    ///   - reservedHeight: The height to keep visible below the photo.
    /// - Returns: The height for the photo.
    static func photoHeight(width: CGFloat, aspectRatio: CGFloat, visibleHeight: CGFloat, reservedHeight: CGFloat) -> CGFloat {
        min(width / aspectRatio, max(visibleHeight - reservedHeight, visibleHeight / 2))
    }

    private func heights(of subviews: Subviews, width: CGFloat) -> [CGFloat] {
        let text = subviews.dropFirst().map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        let photo = Self.photoHeight(
            width: width,
            aspectRatio: photoAspectRatio,
            visibleHeight: visibleHeight,
            reservedHeight: (text.first ?? 0) + firstFactsRowHeight
        )
        return [photo] + text
    }
}
