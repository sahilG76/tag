import DesignTokens
import SwiftUI

extension View {
    /// Darkens what runs behind the status bar, so the clock stays readable over any photo.
    ///
    /// At the accessibility text sizes it hides what is behind the clock, since large text there would run into it.
    ///
    /// The system's own scroll edge effect turns light over light photos, under the app's white clock. Apply this to a view
    /// that itself stays inside the top safe area.
    func statusBarFade() -> some View {
        overlay(alignment: .top) {
            StatusBarFade()
        }
    }
}

private struct StatusBarFade: View {
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Color.clear
            .frame(height: 0)
            .background {
                LinearGradient(
                    colors: (textSize.isAccessibilitySize ? [1, 1, 1, 0] : [0.8, 0.65, 0]).map(Theme.colors.ground.opacity),
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
