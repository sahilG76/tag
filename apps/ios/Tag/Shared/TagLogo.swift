import DesignTokens
import SwiftUI

/// Tag's logo: the word "tag" with the lavender zip tag beside it. Both grow with Dynamic Type.
struct TagLogo: View {
    @ScaledMetric private var point: CGFloat = 1

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 2 * point) {
            Text("tag")
                .font(Theme.Typography.display.font)
                .foregroundStyle(Theme.colors.text)
            LogoZipTag()
                .frame(width: 32 * point, height: 41 * point)
                .padding(.bottom, -4 * point)
                .alignmentGuide(.lastTextBaseline) { $0[.bottom] - 6.2 * point }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tag")
    }
}

/// The logo's flat zip tag: ``TagMark``'s loop and tag in lavender, with the lock box and the strap through it.
private struct LogoZipTag: View {
    var body: some View {
        Canvas { context, size in
            let (transform, scale) = TagMark.fit(in: size)
            let round = StrokeStyle(lineWidth: 11 * scale, lineCap: .round)
            let tag = GraphicsContext.Shading.color(Theme.colors.lavender)
            let deep = GraphicsContext.Shading.color(Theme.colors.lavenderDeep)

            context.stroke(TagMark.loop.applying(transform), with: deep, style: round)
            context.fill(TagMark.tagShape.applying(transform), with: tag)
            context.fill(Self.lockBox.applying(transform), with: deep)
            context.stroke(Self.strap.applying(transform), with: tag, style: round)
        }
    }

    private static let lockBox = Path(roundedRect: CGRect(x: 35, y: 31, width: 30, height: 26), cornerRadius: 5, style: .circular)

    private static let strap = Path { path in
        path.move(to: CGPoint(x: 50, y: 45))
        path.addLine(to: CGPoint(x: 16, y: 68))
    }
}

#Preview {
    TagLogo()
        .padding()
        .background(Theme.colors.ground)
}
