import DesignTokens
import SentrySwift
import SwiftUI

/// The app's three tabs on the system's floating tab bar: Friends, Explore and Profile. A deep link such as `tag://explore` selects a tab.
///
/// It owns the app-wide ``TagStore``, the signed-in person's ``AccountStore``, the ``BoardsModel`` it shares with Profile and
/// the account's ``RecentlyViewed`` products, so tagged state and boards start fresh with each session, and shows the save
/// sheet and toasts over every tab.
struct RootView: View {
    let initialTab: AppTab

    @Environment(APIStore.self) private var api
    @Environment(SessionModel.self) private var session

    /// - Parameter initialTab: The tab shown first.
    init(initialTab: AppTab = .explore) {
        self.initialTab = initialTab
    }

    var body: some View {
        Tabs(
            initialTab: initialTab,
            accountID: session.userID?.uuidString.lowercased(),
            account: APIAccountBackend(api: api)
        ) { [api] accountID in
            TagStore.live(api: api, accountID: accountID)
        }
    }
}

private struct Tabs: View {
    @State private var selection: AppTab
    @State private var tags: TagStore
    @State private var recentlyViewed: RecentlyViewed
    @State private var account: AccountStore
    @State private var toastFloors: [AppTab: CGFloat] = [:]

    init(initialTab: AppTab, accountID: String?, account: any AccountBackend, makeTags: (String?) -> TagStore) {
        _selection = State(initialValue: initialTab)
        _tags = State(initialValue: makeTags(accountID))
        _recentlyViewed = State(initialValue: RecentlyViewed(accountID: accountID))
        _account = State(initialValue: AccountStore(backend: account))
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab("Friends", systemImage: "person.2", value: AppTab.friends) {
                SentryTracedView("Friends") {
                    FriendsFeedView()
                        .measuresToastFloor()
                        .onToastFloorChange { toastFloors[.friends] = $0 }
                }
                .tabBarFade()
                .toolbarColorScheme(.dark, for: .tabBar)
            }
            Tab("Explore", systemImage: "safari", value: AppTab.explore) {
                SentryTracedView("Explore") {
                    ExploreView()
                        .measuresToastFloor()
                        .onToastFloorChange { toastFloors[.explore] = $0 }
                }
                .tabBarFade()
                .toolbarColorScheme(.dark, for: .tabBar)
            }
            Tab("Profile", systemImage: "square.grid.2x2", value: AppTab.profile) {
                SentryTracedView("Profile") {
                    ProfileView { selection = .explore }
                        .measuresToastFloor()
                        .onToastFloorChange { toastFloors[.profile] = $0 }
                }
                .tabBarFade()
                .toolbarColorScheme(.dark, for: .tabBar)
            }
        }
        .slidingTabBar()
        .tint(Theme.colors.text)
        .environment(tags)
        .environment(tags.boards)
        .environment(recentlyViewed)
        .environment(account)
        .tagging(tags, toastFloor: toastFloors[selection] ?? 0)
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
    let api = APIStore()
    RootView()
        .environment(api)
        .environment(SessionModel(backend: APISessionBackend(api: api)))
}
