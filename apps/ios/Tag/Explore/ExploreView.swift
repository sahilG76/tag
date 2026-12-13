import SwiftUI

/// The Explore tab's root. Debug builds show the developer-only product list until the ranked feed exists.
struct ExploreView: View {
    var body: some View {
        TabScreen(title: "Explore") {
            #if DEBUG
            DevExploreView()
            #endif
        }
    }
}

#Preview {
    ExploreView()
        .environment(APIStore())
}
