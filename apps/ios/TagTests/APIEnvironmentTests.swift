import Foundation
import Testing

@testable import Tag

@Suite struct APIEnvironmentTests {
    private func defaults(_ value: String?) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "APIEnvironmentTests-\(UUID().uuidString)")!
        if let value { defaults.set(value, forKey: APIEnvironment.overrideKey) }
        return defaults
    }

    @Test func usesProductionWithoutAnOverride() {
        #expect(APIEnvironment.resolve(from: defaults(nil)) == .production)
    }

    @Test func usesAStoredPREnvironment() throws {
        let url = try #require(URL(string: "https://api-tag-pr-12.up.railway.app"))
        #expect(APIEnvironment.resolve(from: defaults(url.absoluteString)) == .custom(url))
    }

    @Test func ignoresAnInvalidOverride() {
        #expect(APIEnvironment.resolve(from: defaults("not a url")) == .production)
    }

    @Test func treatsTheProductionURLAsProduction() {
        #expect(APIEnvironment.resolve(from: defaults(APIEnvironment.productionURL.absoluteString)) == .production)
    }

    @Test(arguments: [
        ("api-tag-pr-12.up.railway.app", "https://api-tag-pr-12.up.railway.app"),
        ("  https://api-tag-pr-12.up.railway.app/v1/health?x=1  ", "https://api-tag-pr-12.up.railway.app"),
        ("http://localhost:3000", "http://localhost:3000"),
    ])
    func parsesOrigins(input: String, expected: String) {
        #expect(APIEnvironment.parseOrigin(input)?.absoluteString == expected)
    }

    @Test(arguments: ["", "   ", "ftp://example.com", "https://"])
    func rejectsInvalidOrigins(input: String) {
        #expect(APIEnvironment.parseOrigin(input) == nil)
    }
}
