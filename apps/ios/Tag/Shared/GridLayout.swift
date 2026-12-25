import DesignTokens
import SwiftUI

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

    /// The gap between columns.
    var columnSpacing: CGFloat {
        self == .compact ? Theme.Spacing.space2 : Theme.Spacing.space3
    }

    /// The gap between cards in a column.
    var rowSpacing: CGFloat {
        self == .compact ? Theme.Spacing.space2 : Theme.Spacing.space4
    }

    /// The height of a card's title and price · store, used to balance columns before cards are measured.
    var estimatedDetailsHeight: CGFloat {
        showsDetails
            ? Theme.Spacing.space2 + Theme.Typography.label.lineHeight + Theme.Typography.caption.lineHeight
            : 0
    }
}
