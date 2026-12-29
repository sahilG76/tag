import DesignTokens
import SwiftUI

extension View {
    /// Darkens what runs behind the status bar, so the clock stays readable over any photo.
    ///
    /// The system's own scroll edge effect turns light over light photos, under the app's white clock. Apply this to a view
    /// that itself stays inside the top safe area.
    func statusBarFade() -> some View {
        overlay(alignment: .top) {
            Color.clear
                .frame(height: 0)
                .background {
                    LinearGradient(
                        colors: [Theme.colors.ground.opacity(0.75), Theme.colors.ground.opacity(0)], startPoint: .top, endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .top)
                }
                .allowsHitTesting(false)
        }
    }
}
