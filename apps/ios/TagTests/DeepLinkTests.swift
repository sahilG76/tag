import Foundation
import Testing

@testable import Tag

@Suite struct DeepLinkTests {
    @Test(arguments: [
        ("tag://friends", AppTab.friends),
        ("tag://explore", AppTab.explore),
        ("tag://profile", AppTab.profile),
        ("TAG://Explore", AppTab.explore),
    ])
    func opensTheNamedTab(link: String, tab: AppTab) throws {
        let url = try #require(URL(string: link))
        #expect(AppTab(deepLink: url) == tab)
    }

    @Test(arguments: ["tag://boards", "tag:explore", "https://explore", "other://explore"])
    func ignoresUnknownLinks(link: String) throws {
        let url = try #require(URL(string: link))
        #expect(AppTab(deepLink: url) == nil)
    }
}

@Suite struct PendingTabTests {
    @Test func opensOnFriendsOnlyWithFriends() {
        #expect(PendingTab().initialTab(hasFriends: true) == .friends)
        #expect(PendingTab().initialTab(hasFriends: false) == .profile)
    }

    @Test func keepsTheLatestTabADeepLinkNamed() throws {
        var pending = PendingTab()
        pending.receive(try #require(URL(string: "tag://friends")))
        pending.receive(try #require(URL(string: "tag://explore")))
        #expect(pending.initialTab(hasFriends: true) == .explore)
    }

    @Test func ignoresOtherURLs() throws {
        var pending = PendingTab()
        pending.receive(try #require(URL(string: "tag://explore")))
        pending.receive(try #require(URL(string: "com.googleusercontent.apps.123:/oauth2redirect")))
        #expect(pending.initialTab(hasFriends: false) == .explore)
    }
}
