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
