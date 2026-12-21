import DesignTokens
import SentrySwift
import SwiftUI

/// The app's three tabs on the system's floating tab bar: Friends, Explore and Profile. A deep link such as `tag://explore` selects a tab.
///
/// It owns the app-wide ``TagStore``, so tagged state starts fresh with each session, and shows the save sheet and tagging toasts over every tab.
struct RootView: View {
    let initialTab: AppTab

    @Environment(APIStore.self) private var api

    /// - Parameter initialTab: The tab shown first.
    init(initialTab: AppTab = .explore) {
        self.initialTab = initialTab
    }

    var body: some View {
        Tabs(initialTab: initialTab, tags: TagStore(backend: APITaggingBackend(api: api)))
    }
}

private struct Tabs: View {
    @State private var selection: AppTab
    @State private var tags: TagStore

    init(initialTab: AppTab, tags: TagStore) {
        _selection = State(initialValue: initialTab)
        _tags = State(initialValue: tags)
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
        .environment(tags)
        .tagging(tags)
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
