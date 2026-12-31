import DesignTokens
import SwiftUI

/// The one item of a product's quick actions menu: Suggest less like this. A tagged product has none, since Explore no
/// longer suggests it.
struct QuickActions: View {
    /// The name of the action that hides a product from Explore.
    static let suggestLessTitle = "Suggest less like this"

    let product: ProductCard
    /// Runs after the product is hidden.
    var onHide: () -> Void = {}

    @Environment(TagStore.self) private var tags
    @Environment(HiddenProducts.self) private var hidden

    var body: some View {
        if !tags.isTagged(product) {
            Button(Self.suggestLessTitle, systemImage: "minus.circle") {
                hidden.hide(product.id)
                onHide()
            }
        }
    }
}

/// The … that opens a product's ``QuickActions``, with a 44 pt touch target.
struct QuickActionsButton: View {
    let product: ProductCard
    let color: Color
    var onHide: () -> Void = {}

    var body: some View {
        Menu {
            QuickActions(product: product, onHide: onHide)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More options")
    }
}

extension View {
    /// Opens a product's ``QuickActions`` on press and hold, with the system's lift, blur and haptic.
    ///
    /// - Parameter product: The product, or `nil` for no menu.
    @ViewBuilder func quickActionsOnHold(_ product: ProductCard?) -> some View {
        if let product {
            contentShape(.contextMenuPreview, .rect(cornerRadius: PhotoGrid.cardRadius))
                .contextMenu { QuickActions(product: product) }
        } else {
            self
        }
    }
}
