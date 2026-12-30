import DesignTokens
import SwiftUI
import UIKit

/// The 3D zip tag from the "Zip tag · 3D viewer" artboard, turning around its vertical axis.
///
/// It is built from the artboard's own planes in the artboard's own units. ``height`` and ``angle`` apply at once, for
/// a finger to drive. The spin and the springs run in Core Animation, off the main thread, on layers of their own,
/// so either can start or stop without the tag jumping.
final class ZipTagView: UIView {
    /// How long one full turn takes once the spin has settled, in seconds.
    static let turnDuration = 1.4

    /// The artboard's resting Turn (Y), in radians.
    static let restingAngle = 40 * CGFloat.pi / 180

    /// The most room the tag takes from top to bottom over a full turn, as a share of ``height``.
    static let turningRoom: CGFloat = 1.11

    /// Asks for every frame the screen can show while the tag moves.
    static let frameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    private static let steadySpeed = 2 * CGFloat.pi / turnDuration
    private static let settling = 0.25

    private let rebound = CALayer()
    private let stage = CALayer()
    private let turntable = CATransformLayer()
    private let steadyTurn = CATransformLayer()
    private let extraTurn = CATransformLayer()
    /// Whether the tag turns by itself.
    private(set) var isSpinning = false

    private let tallest: CGFloat

    /// The height the tag is drawn for, at twice the screen's pixels so every edge is smoothed as it is scaled down.
    private var sharpHeight: CGFloat {
        didSet { stage.rasterizationScale = 2 * traitCollection.displayScale * max(sharpHeight, 1) / tallest }
    }

    private var isSpringing: Bool { rebound.animation(forKey: "spring") != nil }

    /// How tall the whole tag stands, strap included, in points.
    var height: CGFloat {
        didSet {
            withoutAnimation {
                stage.transform = CATransform3DMakeScale(height / tallest, height / tallest, 1)
                sharpHeight = isSpringing ? max(sharpHeight, height) : height
            }
        }
    }

    /// How far the tag is turned around its vertical axis, in radians, apart from what the spin adds.
    var angle = ZipTagView.restingAngle {
        didSet { withoutAnimation { turntable.transform = CATransform3DMakeRotation(angle, 0, 1, 0) } }
    }

    /// The height on screen right now, springs included.
    var visibleHeight: CGFloat {
        height * (rebound.presentation()?.value(forKeyPath: "transform.scale.x") as? CGFloat ?? 1)
    }

    /// Creates the tag at its tallest.
    /// - Parameter tallest: The tallest the tag will stand, in points. It is drawn sharp for that height.
    init(tallest: CGFloat) {
        self.tallest = tallest
        height = tallest
        sharpHeight = tallest
        super.init(frame: CGRect(x: 0, y: 0, width: tallest, height: tallest))
        isUserInteractionEnabled = false
        let model = ZipTagModel(unit: tallest / ZipTagModel.height)

        for layer in [rebound, stage] {
            layer.bounds = bounds
            layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / model.viewingDistance
        stage.sublayerTransform = perspective

        let tilt = CATransformLayer()
        tilt.transform = CATransform3DMakeRotation(-10 * .pi / 180, 1, 0, 0)
        tilt.position = CGPoint(x: bounds.midX, y: bounds.midY + model.centerOffset)
        turntable.transform = CATransform3DMakeRotation(angle, 0, 1, 0)
        let lean = CATransformLayer()
        lean.transform = CATransform3DMakeRotation(30 * .pi / 180, 0, 0, 1)

        stage.shouldRasterize = true
        stage.rasterizationScale = 2 * traitCollection.displayScale

        layer.addSublayer(rebound)
        rebound.addSublayer(stage)
        stage.addSublayer(tilt)
        tilt.addSublayer(turntable)
        turntable.addSublayer(steadyTurn)
        steadyTurn.addSublayer(extraTurn)
        extraTurn.addSublayer(lean)
        model.planes().forEach(lean.addSublayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// Turns the tag by itself, one turn after another, until ``reset()``.
    /// - Parameter speed: How fast it is already turning, in radians per second. It eases from there to its own speed.
    func startSpinning(from speed: CGFloat) {
        isSpinning = true
        let start = CACurrentMediaTime()

        let steady = CABasicAnimation(keyPath: "transform.rotation.y")
        steady.fromValue = 0
        steady.toValue = 2 * CGFloat.pi
        steady.duration = Self.turnDuration
        steady.repeatCount = .infinity
        steady.beginTime = start
        steady.isRemovedOnCompletion = false
        steady.preferredFrameRateRange = Self.frameRate
        steadyTurn.add(steady, forKey: "spin")

        let extra = CAKeyframeAnimation(keyPath: "transform.rotation.y")
        extra.duration = 8 * Self.settling
        extra.values = (0...96).map { step in
            let elapsed = extra.duration * Double(step) / 96
            return (speed - Self.steadySpeed) * Self.settling * (1 - exp(-elapsed / Self.settling))
        }
        extra.beginTime = start
        extra.fillMode = .forwards
        extra.isRemovedOnCompletion = false
        extra.preferredFrameRateRange = Self.frameRate
        extraTurn.add(extra, forKey: "spin")
    }

    /// Changes ``height`` and springs to it from the height on screen.
    /// - Parameter newHeight: The height to end on, in points.
    func spring(to newHeight: CGFloat) {
        let ratio = visibleHeight / max(newHeight, 1)
        rebound.removeAnimation(forKey: "spring")
        height = newHeight
        guard newHeight > 1, abs(ratio - 1) > 0.001 else { return }
        let spring = CASpringAnimation(perceptualDuration: 0.35, bounce: 0.3)
        spring.keyPath = "transform.scale"
        spring.fromValue = ratio
        spring.toValue = 1
        spring.duration = spring.settlingDuration
        spring.preferredFrameRateRange = Self.frameRate
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, !self.isSpringing else { return }
            self.withoutAnimation { self.sharpHeight = self.height }
        }
        rebound.add(spring, forKey: "spring")
        CATransaction.commit()
        withoutAnimation { sharpHeight = max(ratio, 1) * newHeight }
    }

    /// Puts the tag back to its resting angle with nothing running.
    func reset() {
        isSpinning = false
        [rebound, steadyTurn, extraTurn].forEach { $0.removeAllAnimations() }
        angle = Self.restingAngle
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}

/// The artboard's shapes as solids: a body, a lock box and a strap along a curve.
///
/// Coordinates are the artboard's: y points down, z points at the viewer, and the origin is the body's middle.
@MainActor private struct ZipTagModel {
    /// The tag's height on the artboard as it leans, strap included.
    static let height: CGFloat = 540

    /// Points per artboard unit.
    let unit: CGFloat

    /// The artboard's 1100 perspective, which it applies outside its 0.8 scale.
    var viewingDistance: CGFloat { 1100 / 0.8 * unit }

    /// How far below the middle the origin sits for the tag to reach as far up as down over a full turn.
    var centerOffset: CGFloat { 72 * unit }

    private let base = UIColor(Theme.colors.lavender)

    init(unit: CGFloat) { self.unit = unit }

    func planes() -> [CALayer] { body() + box() + strap() }

    private func body() -> [CALayer] {
        let area = CGRect(x: -100, y: -200, width: 200, height: 410)
        let back = drawing(of: area) { fillFace(outline) }
        let front = drawing(of: area) {
            fillFace(outline)
            fill(word, UIColor(Theme.colors.ink))
        }
        return solid(outline, area: area, depth: -8...8, back: back, front: front, side: shade(0.84))
    }

    private func box() -> [CALayer] {
        let area = CGRect(x: -27, y: -134, width: 54, height: 46)
        let shape = CGMutablePath()
        shape.addRoundedRect(in: area, cornerWidth: 8, cornerHeight: 8)
        let face = drawing(of: area) { fillFace(shape) }
        return solid(shape, area: area, depth: -14...26, back: face, front: face, side: shade(0.72))
    }

    /// A shape with thickness: a face at each end and walls around the edge.
    ///
    /// Only the sides that face the viewer are drawn, so no side can show through another.
    private func solid(
        _ shape: CGPath, area: CGRect, depth: ClosedRange<CGFloat>, back: CGImage?, front: CGImage?, side: UIColor
    ) -> [CALayer] {
        let backFace = plane(area, back)
        backFace.transform = CATransform3DRotate(CATransform3DMakeTranslation(0, 0, depth.lowerBound * unit), .pi, 0, 1, 0)
        let frontFace = plane(area, front)
        frontFace.zPosition = depth.upperBound * unit
        let thickness = depth.upperBound - depth.lowerBound
        let walls = shape.edges().map { start, end in
            let wall = CALayer()
            wall.backgroundColor = side.cgColor
            wall.allowsEdgeAntialiasing = true
            let length = hypot(end.x - start.x, end.y - start.y) + 0.8
            wall.bounds = CGRect(x: 0, y: 0, width: length * unit, height: thickness * unit)
            var transform = CATransform3DMakeTranslation(
                (start.x + end.x) / 2 * unit, (start.y + end.y) / 2 * unit, (depth.lowerBound + depth.upperBound) / 2 * unit
            )
            transform = CATransform3DRotate(transform, atan2(end.y - start.y, end.x - start.x), 0, 0, 1)
            wall.transform = CATransform3DRotate(transform, .pi / 2, 1, 0, 0)
            return wall
        }
        let sides = walls + [backFace, frontFace]
        sides.forEach { $0.isDoubleSided = false }
        return sides
    }

    private func strap() -> [CALayer] { StrapCurve.all.flatMap(surfaces) + strapSides() }

    private func surfaces(of curve: StrapCurve) -> [CALayer] {
        var travelled: CGFloat = 0
        return curve.pieces().flatMap { piece in
            let area = CGRect(x: travelled - 1, y: -11, width: piece.length + 2, height: 22)
            travelled += piece.length
            let image = drawing(of: area) {
                fill(CGPath(rect: area, transform: nil), base)
                guard curve.hasTeeth else { return }
                for tooth in stride(from: (area.minX / 9).rounded(.down) * 9 + 6, to: area.maxX, by: 9) {
                    fill(CGPath(rect: CGRect(x: tooth, y: -11, width: 3, height: 22), transform: nil), shade(0.66))
                }
            }
            return [-2.5, 2.5].map { offset in
                let surface = plane(area, image)
                surface.position = .zero
                let y = piece.y - offset * sin(piece.angle)
                let z = piece.z + offset * cos(piece.angle)
                var transform = CATransform3DMakeTranslation(0, y * unit, z * unit)
                transform = CATransform3DRotate(transform, piece.angle, 1, 0, 0)
                surface.transform = CATransform3DRotate(transform, .pi / 2, 0, 0, 1)
                return surface
            }
        }
    }

    /// The strap's two long edges, each drawn in one piece so the loop has no corners.
    private func strapSides() -> [CALayer] {
        let line = StrapCurve.line()
        let edge = line.copy(strokingWithWidth: 5, lineCap: .butt, lineJoin: .round, miterLimit: 1)
        let area = edge.boundingBoxOfPath
        let image = drawing(of: area) { fill(edge, shade(0.84)) }
        return [-11, 11].map { x in
            let side = plane(area, image)
            side.position = .zero
            let transform = CATransform3DMakeTranslation(x * unit, area.midY * unit, area.midX * unit)
            side.transform = CATransform3DRotate(transform, -.pi / 2, 0, 1, 0)
            return side
        }
    }

    private var outline: CGPath {
        let path = CGMutablePath()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x - 100, y: y - 200) }
        path.move(to: point(82, 0))
        path.addLine(to: point(118, 0))
        path.addLine(to: point(118, 58))
        path.addQuadCurve(to: point(150, 99), control: point(118, 92))
        path.addLine(to: point(180, 104))
        path.addQuadCurve(to: point(200, 128), control: point(200, 107))
        path.addLine(to: point(200, 390))
        path.addQuadCurve(to: point(180, 410), control: point(200, 410))
        path.addLine(to: point(20, 410))
        path.addQuadCurve(to: point(0, 390), control: point(0, 410))
        path.addLine(to: point(0, 128))
        path.addQuadCurve(to: point(20, 104), control: point(0, 107))
        path.addLine(to: point(50, 99))
        path.addQuadCurve(to: point(82, 58), control: point(82, 92))
        path.closeSubpath()
        return path
    }

    private var word: CGPath {
        let size: CGFloat = 112
        let font = UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: Theme.Typography.family, .face: "Bold"]), size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "tag", attributes: [.font: font, .kern: -0.05 * size]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let baseline = (font.ascender + font.descender) / 2
        let placed = CGAffineTransform(translationX: 0, y: 90).rotated(by: -.pi / 2).translatedBy(x: -width / 2, y: baseline)
        let letters = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            for index in 0..<CTRunGetGlyphCount(run) {
                var glyph = CGGlyph()
                var origin = CGPoint.zero
                CTRunGetGlyphs(run, CFRange(location: index, length: 1), &glyph)
                CTRunGetPositions(run, CFRange(location: index, length: 1), &origin)
                guard let letter = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
                letters.addPath(letter, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: origin.x, ty: 0).concatenating(placed))
            }
        }
        return letters
    }

    private static let margin: CGFloat = 4

    /// Draws one plane in artboard units, with a clear margin so its edges stay smooth when it is turned.
    private func drawing(of area: CGRect, _ draw: () -> Void) -> CGImage? {
        let padded = area.insetBy(dx: -Self.margin, dy: -Self.margin)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 4
        format.preferredRange = .standard
        let size = CGSize(width: padded.width * unit, height: padded.height * unit)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.scaleBy(x: unit, y: unit)
            context.cgContext.translateBy(x: -padded.minX, y: -padded.minY)
            draw()
        }.cgImage
    }

    private func fill(_ path: CGPath, _ color: UIColor) {
        color.setFill()
        UIBezierPath(cgPath: path).fill()
    }

    /// Fills a solid's face a little past its outline, so nothing shows between it and the walls.
    private func fillFace(_ shape: CGPath) {
        fill(shape, base)
        fill(shape.copy(strokingWithWidth: 1.5, lineCap: .round, lineJoin: .round, miterLimit: 1), base)
    }

    private func plane(_ area: CGRect, _ image: CGImage?) -> CALayer {
        let padded = area.insetBy(dx: -Self.margin, dy: -Self.margin)
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: padded.width * unit, height: padded.height * unit)
        layer.position = CGPoint(x: padded.midX * unit, y: padded.midY * unit)
        layer.contents = image
        layer.minificationFilter = .trilinear
        layer.minificationFilterBias = -0.5
        layer.allowsEdgeAntialiasing = true
        return layer
    }

    private func shade(_ factor: CGFloat) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        base.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return UIColor(red: red * factor, green: green * factor, blue: blue * factor, alpha: alpha)
    }
}

private extension CGPath {
    /// The straight pieces that follow a closed path, with every curve split into eight.
    func edges() -> [(CGPoint, CGPoint)] {
        var edges: [(CGPoint, CGPoint)] = []
        var start = CGPoint.zero
        var current = CGPoint.zero
        func add(to point: CGPoint) {
            if hypot(point.x - current.x, point.y - current.y) > 0.01 { edges.append((current, point)) }
            current = point
        }
        applyWithBlock { element in
            let points = element.pointee.points
            let from = current
            switch element.pointee.type {
            case .moveToPoint:
                start = points[0]
                current = start
            case .addLineToPoint:
                add(to: points[0])
            case .addQuadCurveToPoint:
                for step in 1...8 {
                    let t = CGFloat(step) / 8, u = 1 - t
                    let weights = (u * u, 2 * u * t, t * t)
                    add(to: CGPoint(
                        x: weights.0 * from.x + weights.1 * points[0].x + weights.2 * points[1].x,
                        y: weights.0 * from.y + weights.1 * points[0].y + weights.2 * points[1].y
                    ))
                }
            case .addCurveToPoint:
                for step in 1...8 {
                    let t = CGFloat(step) / 8, u = 1 - t
                    let weights = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
                    add(to: CGPoint(
                        x: weights.0 * from.x + weights.1 * points[0].x + weights.2 * points[1].x + weights.3 * points[2].x,
                        y: weights.0 * from.y + weights.1 * points[0].y + weights.2 * points[1].y + weights.3 * points[2].y
                    ))
                }
            case .closeSubpath:
                add(to: start)
            @unknown default:
                break
            }
        }
        return edges
    }
}

/// One cubic curve of the strap, in the plane that cuts the tag from front to back.
private struct StrapCurve {
    /// A straight piece of the curve: its middle, its length and how it leans, in radians.
    struct Piece {
        let y: CGFloat
        let z: CGFloat
        let length: CGFloat
        let angle: CGFloat
    }

    /// The artboard's three curves: up and over the back, down into the lock box, and out the front.
    static let all = [
        StrapCurve(points: [(-196, 0), (-340, 0), (-420, -150), (-300, -230)], count: 36, hasTeeth: true),
        StrapCurve(points: [(-300, -230), (-200, -290), (-111, -190), (-111, -40)], count: 32, hasTeeth: true),
        StrapCurve(points: [(-111, -40), (-111, 20), (-111, 90), (-111, 170)], count: 6, hasTeeth: false),
    ]

    /// The middle of the whole strap seen from the side, with z across and y down.
    static func line() -> CGPath {
        let line = CGMutablePath()
        for (index, curve) in all.enumerated() {
            for step in (index == 0 ? 0 : 1)...48 {
                let point = curve.point(at: CGFloat(step) / 48)
                let place = CGPoint(x: point.z, y: point.y)
                if line.isEmpty { line.move(to: place) } else { line.addLine(to: place) }
            }
        }
        return line
    }

    let points: [(y: CGFloat, z: CGFloat)]
    let count: Int
    let hasTeeth: Bool

    func pieces() -> [Piece] {
        (0..<count).map { index in
            let start = point(at: CGFloat(index) / CGFloat(count))
            let end = point(at: CGFloat(index + 1) / CGFloat(count))
            return Piece(
                y: (start.y + end.y) / 2, z: (start.z + end.z) / 2,
                length: hypot(end.y - start.y, end.z - start.z),
                angle: atan2(end.z - start.z, end.y - start.y)
            )
        }
    }

    private func point(at t: CGFloat) -> (y: CGFloat, z: CGFloat) {
        let u = 1 - t
        let weights = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
        return zip(points, weights).reduce((y: 0, z: 0)) { ($0.y + $1.0.y * $1.1, $0.z + $1.0.z * $1.1) }
    }
}
