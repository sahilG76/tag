import DesignTokens
import SentrySwift
import SwiftUI

/// The app's three tabs on the system's floating tab bar: Friends, Explore and Profile. A deep link such as `tag://explore` selects a tab.
struct RootView: View {
    @State private var selection: AppTab

    /// - Parameter initialTab: The tab shown first.
    init(initialTab: AppTab = .explore) {
        _selection = State(initialValue: initialTab)
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab("Friends", systemImage: "person.2", value: AppTab.friends) {
                SentryTracedView("Friends") {
                    FriendsFeedView()
                }
            }
            Tab("Explore", systemImage: "safari", value: AppTab.explore) {
                SentryTracedView("Explore") {
                    ExploreView()
                }
            }
            Tab("Profile", systemImage: "square.grid.2x2", value: AppTab.profile) {
                SentryTracedView("Profile") {
                    ProfileView { selection = .explore }
                }
            }
        }
        .tint(Theme.colors.text)
        .preferredColorScheme(.dark)
        .onOpenURL { url in
            if let tab = AppTab(deepLink: url) { selection = tab }
        }
    }
}

/// The tabs on the floating tab bar.
enum AppTab: Hashable {
    case friends
    case explore
    case profile
}

#Preview {
    RootView()
        .environment(APIStore())
}
