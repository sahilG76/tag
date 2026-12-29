import DesignTokens
import NukeUI
import SwiftUI

/// A board card on Profile · Boards: the cover collage (one large photo, two stacked) with the friends ↔ lock chip,
/// then the name and "7 Tags · Friends" below. A friend's board has no chip, and only "7 Tags".
struct BoardCardView: View {
    let board: BoardSummary
    let layout: GridLayout
    /// Switches who can see the board, or `nil` on a friend's board, which is read-only.
    var toggleVisibility: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BoardCover(cover: board.cover, layout: layout)
                .frame(height: layout.coverHeight)
                .clipShape(.rect(cornerRadius: layout.coverRadius))
                .overlay(alignment: .topTrailing) {
                    if let toggleVisibility { visibilityChip(toggleVisibility) }
                }
            VStack(alignment: .leading, spacing: 0) {
                Text(board.name)
                    .font(.custom(Theme.Typography.family, size: layout == .compact ? 13 : 15).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(1)
                Text(toggleVisibility == nil ? board.countLabel : board.cardCaption)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
                    .lineLimit(1)
            }
            .padding(.horizontal, PhotoGrid.textInset)
            .padding(.top, Theme.Spacing.space2)
            .accessibilityElement(children: .combine)
        }
    }

    private func visibilityChip(_ toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            Image(systemName: board.visibility.symbolName)
                .font(.system(size: layout == .compact ? 11 : 14, weight: .semibold))
                .foregroundStyle(Theme.colors.text)
                .frame(width: layout == .compact ? 28 : 36, height: layout == .compact ? 28 : 36)
                .background(Theme.colors.photoChip, in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(layout == .compact ? 0 : 2)
        .accessibilityLabel(board.visibility.toggleAccessibilityLabel)
    }
}

/// A board's cover collage from its first 3 Tags' photos: one large on the left, two stacked on the right.
struct BoardCover: View {
    let cover: [ProductImage]
    let layout: GridLayout

    var body: some View {
        GeometryReader { proxy in
            let large = cover.count > 1 ? (proxy.size.width - PhotoGrid.coverGap) * 0.6 : proxy.size.width
            HStack(spacing: PhotoGrid.coverGap) {
                CoverPhoto(image: cover.first, cdnWidth: layout.cdnWidth)
                    .frame(width: large)
                if cover.count > 1 {
                    VStack(spacing: PhotoGrid.coverGap) {
                        CoverPhoto(image: cover[1], cdnWidth: .compact)
                        if cover.count > 2 {
                            CoverPhoto(image: cover[2], cdnWidth: .compact)
                        }
                    }
                }
            }
        }
        .background(Theme.colors.surfaceRaised)
        .accessibilityHidden(true)
    }
}

/// A product photo that fills the frame it is given, cropped to it, with the blurhash until it loads. `contentShape`
/// keeps the cropped-off part from taking taps meant for what is around it.
struct CoverPhoto: View {
    let image: ProductImage?
    let cdnWidth: CDNWidth

    @State private var placeholder: UIImage?

    var body: some View {
        Theme.colors.surfaceRaised
            .overlay {
                if let placeholder {
                    Image(uiImage: placeholder).resizable()
                }
            }
            .overlay {
                if let url = image?.url(cdnWidth) {
                    LazyImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { state in
                        if let photo = state.image {
                            photo.resizable().scaledToFill()
                        }
                    }
                }
            }
            .clipped()
            .contentShape(.rect)
            .task(id: image?.blurhash) {
                guard let blurhash = image?.blurhash else {
                    placeholder = nil
                    return
                }
                let decoded = await Task.detached(priority: .userInitiated) { BlurHash.image(from: blurhash) }.value
                guard !Task.isCancelled else { return }
                placeholder = decoded
            }
    }
}

extension GridLayout {
    /// A board card's cover height in this layout.
    var coverHeight: CGFloat {
        switch self {
        case .compact: 120
        case .default: 180
        case .wide: 260
        }
    }
}
