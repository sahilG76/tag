import DesignTokens
import SwiftUI

/// The Tag button on a product card's photo, untagged or tagged.
///
/// It only shows the state for now: tapping it opens the save sheet once tagging exists.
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
    }

    let tagged: Bool
    let size: Size

    var body: some View {
        TagMark(filled: tagged)
            .foregroundStyle(tagged ? Theme.colors.ink : Theme.colors.text)
            .frame(width: size.markHeight * 0.9, height: size.markHeight)
            .frame(width: size.rawValue, height: size.rawValue)
            .background(tagged ? Theme.colors.lavender : Theme.colors.photoChip, in: .circle)
            .accessibilityElement()
            .accessibilityLabel(tagged ? "Tagged" : "Tag this")
    }
}

/// Tag's logo mark: a luggage tag on its loop, outlined when untagged and filled when tagged.
struct TagMark: View {
    let filled: Bool

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / Self.viewBox.width, size.height / Self.viewBox.height)
            let offset = CGPoint(
                x: (size.width - Self.viewBox.width * scale) / 2,
                y: (size.height - Self.viewBox.height * scale) / 2
            )
            let transform = Self.markTransform
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: offset.x, y: offset.y))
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

    private static let viewBox = CGSize(width: 270, height: 300)

    private static let markTransform = CGAffineTransform(translationX: -50, y: -100)
        .concatenating(CGAffineTransform(rotationAngle: 26 * .pi / 180))
        .concatenating(CGAffineTransform(translationX: 50 + 70, y: 100 + 66))

    private static let loop = Path { path in
        path.move(to: CGPoint(x: 50, y: 4))
        path.addCurve(to: CGPoint(x: 132, y: -30), control1: CGPoint(x: 50, y: -44), control2: CGPoint(x: 124, y: -72))
        path.addCurve(to: CGPoint(x: 58, y: 44), control1: CGPoint(x: 138, y: 2), control2: CGPoint(x: 92, y: 32))
    }

    private static let tagShape = Path { path in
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
        TagButton(tagged: false, size: .regular)
        TagButton(tagged: true, size: .regular)
        TagButton(tagged: false, size: .feed)
        TagButton(tagged: false, size: .compact)
        TagButton(tagged: true, size: .compact)
    }
    .padding()
    .background(Theme.colors.surfaceRaised)
}
