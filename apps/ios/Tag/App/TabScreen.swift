import DesignTokens
import SwiftUI

/// A tab's root: a navigation stack on the theme's ground color with a large title.
struct TabScreen<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.colors.ground.ignoresSafeArea()
                content
            }
            .navigationTitle(title)
            .toolbarBackground(Theme.colors.ground, for: .navigationBar)
        }
    }
}

