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
    ///
    /// The average speed of Material 3's loading indicator, which turns 140° every 650 ms.
    static let turnDuration = 0.65 * 360 / 140

    /// The artboard's resting Turn (Y), in radians.
    static let restingAngle = 40 * CGFloat.pi / 180

    /// The most room the tag takes from top to bottom over a full turn, as a share of ``height``.
    static let turningRoom: CGFloat = 1.11

    private static let steadySpeed = 2 * CGFloat.pi / turnDuration
    private static let settling = 0.25

    private let rebound = CALayer()
    private let stage = CALayer()
    private let turntable = CATransformLayer()
    private let steadyTurn = CATransformLayer()
    private let extraTurn = CATransformLayer()
    private var isSpinning = false

    private let tallest: CGFloat

    /// How tall the whole tag stands, strap included, in points.
    var height: CGFloat {
        didSet { withoutAnimation { stage.transform = CATransform3DMakeScale(height / tallest, height / tallest, 1) } }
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
        guard !isSpinning else { return }
        isSpinning = true
        let start = CACurrentMediaTime()

        let steady = CABasicAnimation(keyPath: "transform.rotation.y")
        steady.fromValue = 0
        steady.toValue = 2 * CGFloat.pi
        steady.duration = Self.turnDuration
        steady.repeatCount = .infinity
        steady.beginTime = start
        steady.isRemovedOnCompletion = false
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
        extraTurn.add(extra, forKey: "spin")
    }

    /// Changes ``height`` and springs to it from the height on screen.
    /// - Parameter newHeight: The height to end on, in points.
    func spring(to newHeight: CGFloat) {
        let ratio = visibleHeight / max(newHeight, 1)
        rebound.removeAnimation(forKey: "spring")
        height = newHeight
        guard newHeight > 1, abs(ratio - 1) > 0.001 else { return }
        let spring = CASpringAnimation(perceptualDuration: 0.3, bounce: 0.1)
        spring.keyPath = "transform.scale"
        spring.fromValue = ratio
        spring.toValue = 1
        spring.duration = spring.settlingDuration
        rebound.add(spring, forKey: "spring")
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

/// The artboard's planes: nine slices for the body, nine for the lock box, and three layers of strap along a curve.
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
        let edge = shade(0.84)
        return (0..<9).map { index in
            let slice = CAShapeLayer()
            slice.path = outline
            slice.fillColor = (index == 0 || index == 8 ? base : edge).cgColor
            place(slice, width: 200, height: 410)
            slice.position = CGPoint(x: 0, y: 5 * unit)
            slice.zPosition = CGFloat(-8 + index * 2) * unit
            if index == 8 { slice.addSublayer(word()) }
            return slice
        }
    }

    private func box() -> [CALayer] {
        let deep = shade(0.72)
        return (0..<9).map { index in
            let slice = CALayer()
            slice.backgroundColor = (index == 0 || index == 8 ? base : deep).cgColor
            slice.cornerRadius = 8 * unit
            place(slice, width: 54, height: 46)
            slice.position = CGPoint(x: 0, y: -111 * unit)
            slice.zPosition = CGFloat(-14 + index * 5) * unit
            return slice
        }
    }

    private func strap() -> [CALayer] {
        let edge = shade(0.84)
        return StrapCurve.all.flatMap { curve in
            curve.pieces().flatMap { piece in
                let length = piece.length + 5
                let teeth = curve.hasTeeth ? teethImage(length: length) : nil
                return [-2.5, 0, 2.5].map { offset in
                    let plane = CALayer()
                    plane.backgroundColor = (offset == 0 ? edge : base).cgColor
                    if offset != 0 { plane.contents = teeth }
                    plane.cornerRadius = 5 * unit
                    plane.masksToBounds = teeth != nil
                    place(plane, width: length, height: 22)
                    let y = piece.y - offset * sin(piece.angle)
                    let z = piece.z + offset * cos(piece.angle)
                    var transform = CATransform3DMakeTranslation(0, y * unit, z * unit)
                    transform = CATransform3DRotate(transform, piece.angle, 1, 0, 0)
                    plane.transform = CATransform3DRotate(transform, .pi / 2, 0, 0, 1)
                    return plane
                }
            }
        }
    }

    private var outline: CGPath {
        let path = CGMutablePath()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * unit, y: y * unit) }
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

    private func word() -> CALayer {
        let size = 112 * unit
        let font = UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: Theme.Typography.family, .face: "Bold"]), size: size)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "tag", attributes: [.font: font, .kern: -0.05 * size]))
        let letters = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            for index in 0..<CTRunGetGlyphCount(run) {
                var glyph = CGGlyph()
                var origin = CGPoint.zero
                CTRunGetGlyphs(run, CFRange(location: index, length: 1), &glyph)
                CTRunGetPositions(run, CFRange(location: index, length: 1), &origin)
                guard let letter = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
                letters.addPath(letter, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: origin.x, ty: 0))
            }
        }
        let word = CAShapeLayer()
        word.path = letters
        word.fillColor = UIColor(Theme.colors.ink).cgColor
        word.contentsScale = scale
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let baseline = (font.ascender + font.descender) / 2
        word.transform = CATransform3DTranslate(
            CATransform3DRotate(CATransform3DMakeTranslation(100 * unit, 290 * unit, 0), -.pi / 2, 0, 0, 1),
            -width / 2, baseline, 0
        )
        return word
    }

    private func teethImage(length: CGFloat) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let size = CGSize(width: length * unit, height: 22 * unit)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            base.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            shade(0.66).setFill()
            for start in stride(from: 6, to: length, by: 9) {
                context.fill(CGRect(x: start * unit, y: 0, width: 3 * unit, height: size.height))
            }
        }.cgImage
    }

    private var scale: CGFloat { 4 }

    private func place(_ layer: CALayer, width: CGFloat, height: CGFloat) {
        layer.bounds = CGRect(x: 0, y: 0, width: width * unit, height: height * unit)
        layer.contentsScale = scale
        layer.allowsEdgeAntialiasing = true
    }

    private func shade(_ factor: CGFloat) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        base.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return UIColor(red: red * factor, green: green * factor, blue: blue * factor, alpha: alpha)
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
        StrapCurve(points: [(-196, 0), (-340, 0), (-420, -150), (-300, -230)], count: 18, hasTeeth: true),
        StrapCurve(points: [(-300, -230), (-200, -290), (-111, -190), (-111, -40)], count: 16, hasTeeth: true),
        StrapCurve(points: [(-111, -40), (-111, 20), (-111, 90), (-111, 170)], count: 6, hasTeeth: false),
    ]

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
