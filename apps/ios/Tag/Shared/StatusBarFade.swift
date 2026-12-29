import DesignTokens
import SwiftUI

extension View {
    /// Darkens what runs behind the status bar, so the clock stays readable over any photo.
    ///
    /// The system's own scroll edge effect turns light over light photos, under the app's white clock. Apply this to a view
    /// that itself stays inside the top safe area.
    func statusBarFade() -> some View {
        overlay(alignment: .top) {
            EdgeFade(reach: 0, stops: [0.8, 0.65, 0], start: .top, end: .bottom)
        }
    }
}

/// A fade into the ground at one edge of the screen.
private struct EdgeFade: View {
    /// How far it reaches into the safe area, in points.
    let reach: CGFloat
    /// How dark it is from the edge inward.
    let stops: [Double]
    let start: UnitPoint
    let end: UnitPoint

    var body: some View {
        Color.clear
            .frame(height: reach)
            .background {
                LinearGradient(colors: stops.map(Theme.colors.ground.opacity), startPoint: start, endPoint: end)
                    .ignoresSafeArea()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
