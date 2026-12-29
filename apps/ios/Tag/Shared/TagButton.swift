import DesignTokens
import SwiftUI

/// The Tag button on a product's photo. Tapping it tags the product and opens the save sheet, or reopens the sheet
/// when it is tagged already. It reads and changes the app-wide ``TagStore``, so the product shows the same state everywhere.
struct TagButton: View {
    /// The button's diameter: 34 pt in Default and Wide, 24 pt in Compact, 28 pt on Friends feed cards.
    enum Size: CGFloat, Sendable {
        case regular = 34
        case compact = 24
        case feed = 28

        /// The tag mark's size inside the button.
        var markHeight: CGFloat { rawValue * 10 / 17 }

        /// The gap between the button and the photo's corner.
        var inset: CGFloat { self == .compact ? 5 : 8 }

        /// How far the 44 pt touch target reaches past the button on each side.
        var touchOutset: CGFloat { (44 - rawValue) / 2 }
    }

    let product: ProductCard
    let size: Size
    let source: TagSource

    @Environment(TagStore.self) private var tags

    var body: some View {
        let tagged = tags.isTagged(product)
        Button {
            tags.tapTagButton(product, source: source)
        } label: {
            TagButtonFace(tagged: tagged, size: size)
                .padding(size.touchOutset)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .padding(-size.touchOutset)
        .disabled(!tagged && !product.available)
        .opacity(!tagged && !product.available ? 0.4 : 1)
        .sensoryFeedback(.selection, trigger: tagged)
        .accessibilityLabel(tagged ? "Tagged" : "Tag this")
        .accessibilityHint(tagged ? "Change boards or remove" : "Save to your Tags")
    }
}

/// The Tag button's look: a gray chip with an outlined mark, or lavender with a filled mark once tagged.
struct TagButtonFace: View {
    let tagged: Bool
    let size: TagButton.Size

    var body: some View {
        TagMark(filled: tagged)
            .foregroundStyle(tagged ? Theme.colors.ink : Theme.colors.text)
            .frame(width: size.markHeight * 0.9, height: size.markHeight)
            .frame(width: size.rawValue, height: size.rawValue)
            .background(tagged ? Theme.colors.lavender : Theme.colors.photoChip, in: .circle)
            .accessibilityHidden(true)
    }
}

/// Tag's logo mark: a luggage tag on its loop, outlined when untagged and filled when tagged.
struct TagMark: View {
    let filled: Bool

    var body: some View {
        Canvas { context, size in
            let (transform, scale) = Self.fit(in: size)
            let lineWidth = (filled ? 18 : 16) * scale
            let round = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            let shading = GraphicsContext.Shading.foreground

            context.stroke(Self.loop.applying(transform), with: shading, style: round)
            if filled {
                context.fill(Self.tagShape.applying(transform), with: shading)
                context.stroke(Self.string.applying(transform), with: shading, style: round)
            } else {
                context.stroke(Self.tagShape.applying(transform), with: shading, style: round)
            }
        }
        .accessibilityHidden(true)
    }

    /// Leans the mark's paths and centers them in a box, as large as they fit.
    /// - Parameter size: The box to fill.
    /// - Returns: The transform for ``loop`` and ``tagShape``, and its scale for line widths.
    static func fit(in size: CGSize) -> (transform: CGAffineTransform, scale: CGFloat) {
        let scale = min(size.width / viewBox.width, size.height / viewBox.height)
        let transform = markTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (size.width - viewBox.width * scale) / 2,
                y: (size.height - viewBox.height * scale) / 2
            ))
        return (transform, scale)
    }

    private static let viewBox = CGSize(width: 270, height: 300)

    private static let markTransform = CGAffineTransform(translationX: -50, y: -100)
        .concatenating(CGAffineTransform(rotationAngle: 26 * .pi / 180))
        .concatenating(CGAffineTransform(translationX: 50 + 70, y: 100 + 66))

    /// The loop the tag hangs from.
    static let loop = Path { path in
        path.move(to: CGPoint(x: 50, y: 4))
        path.addCurve(to: CGPoint(x: 132, y: -30), control1: CGPoint(x: 50, y: -44), control2: CGPoint(x: 124, y: -72))
        path.addCurve(to: CGPoint(x: 58, y: 44), control1: CGPoint(x: 138, y: 2), control2: CGPoint(x: 92, y: 32))
    }

    /// The tag's outline, before it leans.
    static let tagShape = Path { path in
        path.move(to: CGPoint(x: 41, y: 0))
        path.addLine(to: CGPoint(x: 59, y: 0))
        path.addLine(to: CGPoint(x: 59, y: 29))
        path.addQuadCurve(to: CGPoint(x: 75, y: 49.5), control: CGPoint(x: 59, y: 46))
        path.addLine(to: CGPoint(x: 90, y: 52))
        path.addQuadCurve(to: CGPoint(x: 100, y: 64), control: CGPoint(x: 100, y: 53.5))
        path.addLine(to: CGPoint(x: 100, y: 195))
        path.addQuadCurve(to: CGPoint(x: 90, y: 205), control: CGPoint(x: 100, y: 205))
        path.addLine(to: CGPoint(x: 10, y: 205))
        path.addQuadCurve(to: CGPoint(x: 0, y: 195), control: CGPoint(x: 0, y: 205))
        path.addLine(to: CGPoint(x: 0, y: 64))
        path.addQuadCurve(to: CGPoint(x: 10, y: 52), control: CGPoint(x: 0, y: 53.5))
        path.addLine(to: CGPoint(x: 25, y: 49.5))
        path.addQuadCurve(to: CGPoint(x: 41, y: 29), control: CGPoint(x: 41, y: 46))
        path.closeSubpath()
    }

    private static let string = Path { path in
        path.move(to: CGPoint(x: 50, y: 45))
        path.addLine(to: CGPoint(x: 14, y: 69))
    }
}

#Preview {
    HStack(spacing: 16) {
        TagButtonFace(tagged: false, size: .regular)
        TagButtonFace(tagged: true, size: .regular)
        TagButtonFace(tagged: false, size: .feed)
        TagButtonFace(tagged: false, size: .compact)
        TagButtonFace(tagged: true, size: .compact)
    }
    .padding()
    .background(Theme.colors.surfaceRaised)
}
