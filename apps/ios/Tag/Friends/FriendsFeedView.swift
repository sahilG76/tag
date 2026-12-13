import SwiftUI

/// The Friends tab's root, the Friends feed. Empty until the Friends milestone.
struct FriendsFeedView: View {
    var body: some View {
        TabScreen(title: "Friends") { EmptyView() }
    }
}

#Preview {
    FriendsFeedView()
}
