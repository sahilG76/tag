import DesignTokens
import SwiftUI

/// The measurements every photo grid and row shares: rounded photos run to the screen's edges, and the gap between them matches the phone's black frame.
enum PhotoGrid {
    /// The gap between photos next to each other, about as wide as the phone's black frame beside the outer ones.
    static let gap: CGFloat = 10
    /// The gap between the photos inside one board's cover.
    static let coverGap: CGFloat = 2
    /// The corners of a product photo in a grid.
    static let cardRadius = Theme.Radius.md
    /// The corners of a photo in a Friends feed row.
    static let feedRadius: CGFloat = 14
    /// The corners of a photo in Welcome's staged grid.
    static let welcomeRadius: CGFloat = 10
    /// The space between a photo's edge and the text below it, which keeps text off the screen's edges.
    static let textInset: CGFloat = 10
    /// The space between the screen's edges and the titles and controls above a grid.
    static let headerInset = Theme.Spacing.space4
}

/// How densely a grid of product cards is laid out: Compact, Default or Wide.
enum GridLayout: String, CaseIterable, Identifiable, Sendable {
    case compact
    case `default`
    case wide

    /// The `UserDefaults` key of the layout chosen for Explore and its search results.
    static let exploreKey = "layout.explore"

    var id: Self { self }

    /// The name shown to people and to VoiceOver.
    var title: String {
        switch self {
        case .compact: "Compact"
        case .default: "Default"
        case .wide: "Wide"
        }
    }

    /// Masonry columns: 3, 2 or 1.
    var columns: Int {
        switch self {
        case .compact: 3
        case .default: 2
        case .wide: 1
        }
    }

    /// Whether cards show title and price · store below the photo. Compact shows photos only.
    var showsDetails: Bool { self != .compact }

    /// The photo width requested from the image CDN.
    var cdnWidth: CDNWidth {
        switch self {
        case .compact: .compact
        case .default: .default
        case .wide: .wide
        }
    }

    /// The Tag button's size on a card.
    var tagButtonSize: TagButton.Size {
        self == .compact ? .compact : .regular
    }

    /// The gap between cards in a column. Below a title it is wide enough for the title to belong to its own photo.
    var rowSpacing: CGFloat {
        showsDetails ? Theme.Spacing.space6 : PhotoGrid.gap
    }

    /// The corners of a board's cover.
    var coverRadius: CGFloat {
        self == .compact ? PhotoGrid.cardRadius : 16
    }

    /// The height of a card's title and price · store, used to balance columns before cards are measured.
    var estimatedDetailsHeight: CGFloat {
        showsDetails
            ? Theme.Spacing.space2 + Theme.Typography.label.lineHeight + Theme.Typography.caption.lineHeight
            : 0
    }
}
