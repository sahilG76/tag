import SwiftUI
import UIKit

/// One drag of a Tag in a board's edit mode: which Tag is held, where the finger is, and which Tag's place it should take.
///
/// Card frames are in the grid's coordinate space, finger positions in the global one, so the held Tag stays under the
/// finger while the board scrolls beneath it.
@MainActor
@Observable
final class TagDrag {
    /// The side of the square at a card's top leading corner that picks it up.
    static let handleSize: CGFloat = 48
    /// How far the finger moves before the held Tag can take another place, so cards sliding under it don't trade back.
    static let minimumTravel: CGFloat = 10
    /// How long the other cards get to move out of the way before the held Tag can take another place.
    static let settling: Duration = .milliseconds(250)
    /// How close to the top or bottom edge the finger scrolls the board.
    static let edge: CGFloat = 90
    /// The widest a held card is drawn, so a Wide one doesn't hide the others making room.
    static let widestHeld: CGFloat = 200
    /// The fastest the board scrolls at an edge, in points per frame.
    static let topSpeed: CGFloat = 12

    /// The Tag being dragged, or `nil`.
    private(set) var heldID: String?
    /// The held card's center in the grid's coordinate space, and its size.
    private(set) var center: CGPoint = .zero
    private(set) var size: CGSize = .zero
    /// How large the held card is drawn, and the point in it that stays under the finger.
    private(set) var scale: CGFloat = 1
    private(set) var anchor: UnitPoint = .center
    /// How fast to scroll, in points per frame: up when negative, 0 away from the edges.
    private(set) var scrollSpeed: CGFloat = 0

    /// The part of the screen the board scrolls in, between its bars, in global coordinates.
    @ObservationIgnored var viewport: ClosedRange<CGFloat> = 0...0
    /// Reads where the grid is drawn right now, in global coordinates.
    @ObservationIgnored var gridOrigin: () -> CGPoint = { .zero }

    @ObservationIgnored private var frames: [String: CGRect] = [:]
    @ObservationIgnored private var finger: CGPoint = .zero
    @ObservationIgnored private var grip: CGSize = .zero
    @ObservationIgnored private var lastTarget: String?
    @ObservationIgnored private var lastMove: (point: CGPoint, time: ContinuousClock.Instant)?

    /// Records where a card is in the grid, or `nil` once it's gone.
    func setFrame(_ frame: CGRect?, of id: String) {
        frames[id] = frame
    }

    /// Keeps the held Tag under the finger when the grid moves, as it does while the board scrolls.
    func gridMoved() {
        if heldID != nil { follow() }
    }

    /// The Tag whose handle is at a point, if any.
    ///
    /// - Parameter point: A point in global coordinates.
    func handle(at point: CGPoint) -> String? {
        let point = inGrid(point)
        return frames.first { _, frame in
            CGRect(origin: frame.origin, size: CGSize(width: Self.handleSize, height: Self.handleSize)).contains(point)
        }?.key
    }

    /// Picks a Tag up.
    ///
    /// - Parameters:
    ///   - id: The Tag.
    ///   - point: Where the finger is, in global coordinates.
    func pickUp(_ id: String, at point: CGPoint) {
        guard let frame = frames[id] else { return }
        let start = inGrid(point)
        finger = point
        grip = CGSize(width: frame.midX - start.x, height: frame.midY - start.y)
        size = frame.size
        scale = min(1.04, Self.widestHeld / max(frame.width, 1))
        anchor = UnitPoint(x: (start.x - frame.minX) / max(frame.width, 1), y: (start.y - frame.minY) / max(frame.height, 1))
        lastTarget = nil
        lastMove = nil
        heldID = id
        follow()
    }

    /// Follows the finger, and starts or stops scrolling as it nears an edge.
    ///
    /// - Parameter point: Where the finger is, in global coordinates.
    func move(to point: CGPoint) {
        finger = point
        follow()
        scrollSpeed = Self.scrollSpeed(at: point.y, in: viewport)
    }

    /// The Tag whose place the held one should take now, or `nil` to stay.
    ///
    /// - Parameters:
    ///   - lastID: The board's last Tag, whose place is taken below the end of a column.
    ///   - now: The current time.
    func target(lastID: String?, now: ContinuousClock.Instant = .now) -> String? {
        guard let heldID else { return nil }
        let point = inGrid(finger)
        if let lastMove {
            guard now - lastMove.time >= Self.settling,
                  hypot(point.x - lastMove.point.x, point.y - lastMove.point.y) >= Self.minimumTravel else { return nil }
        }
        let over = frames.first { $0.value.contains(point) }?.key ?? (isBelowItsColumn(point) ? lastID : nil)
        guard let over, over != heldID else {
            lastTarget = nil
            return nil
        }
        guard over != lastTarget else { return nil }
        lastTarget = over
        lastMove = (point, now)
        return over
    }

    /// Stops scrolling and moves the held card to its place in the grid.
    func settle() {
        scrollSpeed = 0
        guard let heldID, let frame = frames[heldID] else { return }
        center = CGPoint(x: frame.midX, y: frame.midY)
        scale = 1
    }

    /// Lets go of the held Tag.
    func release() {
        scrollSpeed = 0
        heldID = nil
    }

    /// How fast to scroll with the finger at a height: faster the closer it is to an edge.
    static func scrollSpeed(at y: CGFloat, in viewport: ClosedRange<CGFloat>) -> CGFloat {
        let intoTop = viewport.lowerBound + edge - y
        let intoBottom = y - (viewport.upperBound - edge)
        if intoTop > 0 { return -topSpeed * min(intoTop / edge, 1) }
        if intoBottom > 0 { return topSpeed * min(intoBottom / edge, 1) }
        return 0
    }

    private func follow() {
        let point = inGrid(finger)
        center = CGPoint(x: point.x + grip.width, y: point.y + grip.height)
    }

    private func inGrid(_ point: CGPoint) -> CGPoint {
        let origin = gridOrigin()
        return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    private func isBelowItsColumn(_ point: CGPoint) -> Bool {
        let column = frames.values.filter { ($0.minX...$0.maxX).contains(point.x) }
        guard let bottom = column.map(\.maxY).max() else { return false }
        return point.y > bottom
    }
}

/// Tells a drag where the grid it sits behind is drawn.
///
/// It asks UIKit, because SwiftUI's global frames leave out the space a scroll view holds open while it refreshes.
struct GridOriginReader: UIViewRepresentable {
    let drag: TagDrag

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        drag.gridOrigin = { [weak view] in view?.convert(.zero, to: nil) ?? .zero }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// Picks a Tag up the moment its handle is pressed. A touch anywhere else is left to scrolling and buttons.
///
/// It belongs on the whole grid, not on a card: a card is rebuilt when it changes columns, which would end the drag.
struct TagHandleGesture: UIGestureRecognizerRepresentable {
    /// Whether a handle is at a point in global coordinates.
    let isHandle: (CGPoint) -> Bool
    /// Told the finger's position in global coordinates when a handle is pressed, and each time it moves.
    let began: (CGPoint) -> Void
    let moved: (CGPoint) -> Void
    /// Told when the drag is over, and whether the Tag was let go rather than interrupted.
    let ended: (_ dropped: Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, isHandle: isHandle)
    }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        context.coordinator.isHandle = isHandle
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        let point = context.converter.location(in: .global)
        switch recognizer.state {
        case .began: began(point)
        case .changed: moved(point)
        case .ended: ended(true)
        case .cancelled, .failed: ended(false)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let converter: CoordinateSpaceConverter
        var isHandle: (CGPoint) -> Bool

        init(converter: CoordinateSpaceConverter, isHandle: @escaping (CGPoint) -> Bool) {
            self.converter = converter
            self.isHandle = isHandle
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            isHandle(converter.location(in: .global))
        }
    }
}
