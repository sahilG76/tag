import DesignTokens
import PhotosUI
import SwiftUI

extension View {
    /// Opens Move and Scale on a photo as soon as it is picked.
    ///
    /// - Parameters:
    ///   - item: The picker's selection, emptied once the screen opens so the same photo can be picked again.
    ///   - unreadable: The picked file isn't a photo the app can read. The screen has closed.
    ///   - choose: Takes the square the person chose. Cancel calls nothing.
    func movesAndScales(
        _ item: Binding<PhotosPickerItem?>,
        unreadable: @escaping () -> Void,
        choose: @escaping (UIImage) -> Void
    ) -> some View {
        modifier(MoveAndScalePresenter(item: item, unreadable: unreadable, choose: choose))
    }
}

private struct MoveAndScalePresenter: ViewModifier {
    private struct Pick: Identifiable {
        let id = UUID()
        let item: PhotosPickerItem
    }

    @Binding var item: PhotosPickerItem?
    let unreadable: () -> Void
    let choose: (UIImage) -> Void

    @State private var pick: Pick?

    func body(content: Content) -> some View {
        content
            .onChange(of: item) {
                guard let item else { return }
                self.item = nil
                pick = Pick(item: item)
            }
            .fullScreenCover(item: $pick) { pick in
                MoveAndScaleView {
                    guard let data = try? await pick.item.loadTransferable(type: Data.self) else { return nil }
                    return await PickedPhoto.read(data)
                } unreadable: {
                    self.pick = nil
                    unreadable()
                } cancel: {
                    self.pick = nil
                } choose: { photo in
                    self.pick = nil
                    choose(photo)
                }
            }
    }
}

/// Move and Scale: drag and zoom a picked photo behind a circle to choose the part a profile shows.
struct MoveAndScaleView: View {
    let load: () async -> UIImage?
    let unreadable: () -> Void
    let cancel: () -> Void
    let choose: (UIImage) -> Void

    @State private var photo: UIImage?
    @State private var cropper = PhotoCropper()

    var body: some View {
        ZStack {
            GeometryReader { screen in
                let circle = Self.circle(in: screen.size)
                ZStack {
                    if let photo {
                        CropScrollViewRepresentable(photo: photo, circle: circle, cropper: cropper)
                    } else {
                        ProgressView().tint(Theme.colors.muted)
                    }
                    CircleFrame(circle: circle)
                }
                .frame(width: screen.size.width, height: screen.size.height)
            }
            .ignoresSafeArea()
            VStack {
                Text("Move and Scale")
                    .font(Theme.Typography.heading.font)
                    .foregroundStyle(Theme.colors.text)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, Theme.Spacing.space4)
                    .allowsHitTesting(false)
                Spacer()
                buttons
            }
        }
        .background(Theme.colors.ground)
        .presentationBackground(Theme.colors.ground)
        .preferredColorScheme(.dark)
        .task {
            let loaded = await load()
            guard !Task.isCancelled else { return }
            if let loaded { photo = loaded } else { unreadable() }
        }
    }

    private var buttons: some View {
        HStack {
            Button(action: cancel) {
                Text("Cancel")
                    .foregroundStyle(Theme.colors.text)
                    .frame(minWidth: 64, minHeight: 52, alignment: .leading)
                    .contentShape(.rect)
            }
            Spacer()
            Button {
                if let photo, let square = cropper.square { choose(PhotoCrop.cut(square, from: photo)) }
            } label: {
                Text("Choose")
                    .foregroundStyle(photo == nil ? Theme.colors.muted : Theme.colors.ink)
                    .padding(.horizontal, Theme.Spacing.space6)
                    .frame(minHeight: 52)
                    .background(photo == nil ? Theme.colors.lineStrong : Theme.colors.lavender, in: .capsule)
                    .contentShape(.capsule)
            }
            .disabled(photo == nil)
        }
        .buttonStyle(.plain)
        .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space4)
    }

    /// The circle's diameter: as wide as the screen allows, leaving room above and below for the title and the buttons.
    static func circle(in screen: CGSize) -> CGFloat {
        max(min(screen.width - 2 * Theme.Spacing.space4, screen.height - 280), 120)
    }
}

/// Dims everything outside the circle and outlines it.
private struct CircleFrame: View {
    let circle: CGFloat

    var body: some View {
        ZStack {
            Theme.colors.ground.opacity(0.7)
                .overlay { Circle().frame(width: circle, height: circle).blendMode(.destinationOut) }
                .compositingGroup()
            Circle()
                .strokeBorder(Theme.colors.text, lineWidth: 1)
                .frame(width: circle, height: circle)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Reads which part of the photo is inside the circle when it is chosen.
@MainActor
private final class PhotoCropper {
    weak var scrollView: CropScrollView?

    var square: CGRect? { scrollView?.square }
}

private struct CropScrollViewRepresentable: UIViewRepresentable {
    let photo: UIImage
    let circle: CGFloat
    let cropper: PhotoCropper

    func makeUIView(context: Context) -> CropScrollView {
        let scrollView = CropScrollView(photo: photo)
        cropper.scrollView = scrollView
        return scrollView
    }

    func updateUIView(_ scrollView: CropScrollView, context: Context) { scrollView.circle = circle }
}

/// The photo behind the circle. Its insets are the space around the circle, so scrolling and pinching spring back whenever the photo would stop covering it.
final class CropScrollView: UIScrollView, UIScrollViewDelegate {
    var circle: CGFloat = 0 {
        didSet { if circle != oldValue { setNeedsLayout() } }
    }

    /// The part of the photo inside the circle.
    var square: CGRect? { crop?.square(offset: contentOffset, zoom: zoomScale) }

    private let photoView: UIImageView
    private var crop: PhotoCrop?
    private var keptSquare: CGRect?

    init(photo: UIImage) {
        photoView = UIImageView(image: photo)
        super.init(frame: .zero)
        delegate = self
        addSubview(photoView)
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        alwaysBounceVertical = true
        decelerationRate = .fast
        scrollsToTop = false
        photoView.layer.minificationFilter = .trilinear
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        isAccessibilityElement = true
        accessibilityLabel = "Photo"
        accessibilityHint = "Swipe up or down to zoom, or use the actions to move it."
        accessibilityTraits = [.image, .adjustable]
        accessibilityCustomActions = [
            moveAction("Move left", CGVector(dx: 1, dy: 0)),
            moveAction("Move right", CGVector(dx: -1, dy: 0)),
            moveAction("Move up", CGVector(dx: 0, dy: 1)),
            moveAction("Move down", CGVector(dx: 0, dy: -1)),
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let photo = photoView.image?.size, bounds.width > 0, circle > 0 else { return }
        let new = PhotoCrop(photo: photo, screen: bounds.size, circle: circle)
        guard new != crop else { return }
        let shown = keptSquare ?? new.centeredSquare
        crop = new
        minimumZoomScale = new.minimumZoom
        maximumZoomScale = new.maximumZoom
        contentInset = UIEdgeInsets(
            top: new.margin.height, left: new.margin.width, bottom: new.margin.height, right: new.margin.width
        )
        let position = new.position(of: shown)
        zoomScale = position.zoom
        contentOffset = position.offset
        keptSquare = shown
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photoView }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { keepSquare() }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { keepSquare() }

    /// Remembers the framing for a new screen size. A resize scrolls the photo before it is laid out again, and that isn't the person's framing.
    private func keepSquare() {
        if let crop, bounds.size == crop.screen { keptSquare = square }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard let crop else { return }
        let isZoomedIn = zoomScale > crop.minimumZoom * 1.01
        zoom(
            to: isZoomedIn ? crop.minimumZoom : crop.minimumZoom * PhotoCrop.doubleTapZoom,
            around: tap.location(in: photoView)
        )
    }

    private func zoom(to zoom: CGFloat, around point: CGPoint) {
        guard let crop else { return }
        let onScreen = photoView.convert(point, to: self)
        let location = CGPoint(x: onScreen.x - contentOffset.x, y: onScreen.y - contentOffset.y)
        let offset = crop.offset(keeping: point, at: location, zoom: zoom)
        UIView.animate(springDuration: 0.35) {
            zoomScale = zoom
            contentOffset = offset
        }
    }

    override var accessibilityValue: String? {
        get { crop.map { "Zoomed to \(Int((zoomScale / $0.minimumZoom * 100).rounded())) percent" } }
        set {}
    }

    override func accessibilityIncrement() { zoomInPlace(by: 1.25) }

    override func accessibilityDecrement() { zoomInPlace(by: 0.8) }

    private func zoomInPlace(by factor: CGFloat) {
        guard let crop, let square else { return }
        zoom(to: crop.clamped(zoom: zoomScale * factor), around: CGPoint(x: square.midX, y: square.midY))
    }

    private func moveAction(_ name: String, _ direction: CGVector) -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: name) { [weak self] _ in self?.move(direction) ?? false }
    }

    private func move(_ direction: CGVector) -> Bool {
        guard let crop else { return false }
        let step = crop.circle / 5
        let wanted = CGPoint(x: contentOffset.x + direction.dx * step, y: contentOffset.y + direction.dy * step)
        let offset = crop.clamped(offset: wanted, zoom: zoomScale)
        guard abs(offset.x - contentOffset.x) + abs(offset.y - contentOffset.y) > 0.5 else { return false }
        setContentOffset(offset, animated: true)
        return true
    }
}
