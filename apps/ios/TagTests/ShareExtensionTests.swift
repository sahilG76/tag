import Foundation
import Testing
@testable import Tag

struct ShareExtensionTests {
    @Test(arguments: [
        ("https://www.example.com/products/a?utm_source=x", "www.example.com"),
        ("http://localhost:8174/product.html", "localhost:8174"),
        ("HTTPS://shop.example.com", "shop.example.com"),
    ])
    func showsTheStoresAddress(url: String, address: String) throws {
        #expect(SharedLink(try #require(URL(string: url)))?.storeAddress == address)
    }

    @Test(arguments: ["file:///tmp/page.html", "mailto:someone@example.com", "tag://profile"])
    func refusesALinkThatIsNotAWebPage(url: String) throws {
        #expect(SharedLink(try #require(URL(string: url))) == nil)
    }

    @Test func isInDebugBuildsAndSharesTheAppsKeychainGroup() throws {
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        let share = try #require(Bundle(url: plugIns.appending(path: "TagShare.appex")))
        #expect(share.object(forInfoDictionaryKey: "TagSessionKeychainGroup") as? String == SharedKeychainItem.group)
        #expect(SharedKeychainItem.group?.hasSuffix("com.sahbuilds.tag.session") == true)
    }
}
