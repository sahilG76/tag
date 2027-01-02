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
        #expect(APIEnvironment.resolve(from: defaults(nil), launchArguments: [:]) == .production)
    }

    @Test func usesAStoredPREnvironment() throws {
        let url = try #require(URL(string: "https://api-tag-pr-12.up.railway.app"))
        #expect(APIEnvironment.resolve(from: defaults(url.absoluteString), launchArguments: [:]) == .custom(url))
    }

    @Test func ignoresAnInvalidOverride() {
        #expect(APIEnvironment.resolve(from: defaults("not a url"), launchArguments: [:]) == .production)
    }

    @Test func treatsTheProductionURLAsProduction() {
        #expect(APIEnvironment.resolve(from: defaults(APIEnvironment.productionURL.absoluteString), launchArguments: [:]) == .production)
    }

    @Test func remembersTheLaunchArgument() throws {
        let defaults = defaults("https://api-tag-pr-12.up.railway.app")
        let mac = APIEnvironment.custom(try #require(URL(string: "http://localhost:3000")))
        #expect(APIEnvironment.resolve(from: defaults, launchArguments: ["apiBaseURL": "http://localhost:3000"]) == mac)
        #expect(APIEnvironment.resolve(from: defaults, launchArguments: [:]) == mac)
    }

    @Test func aProductionLaunchArgumentClearsTheRememberedServer() {
        let defaults = defaults("https://api-tag-pr-12.up.railway.app")
        let argument = ["apiBaseURL": APIEnvironment.productionURL.absoluteString]
        #expect(APIEnvironment.resolve(from: defaults, launchArguments: argument) == .production)
        #expect(APIEnvironment.resolve(from: defaults, launchArguments: [:]) == .production)
    }

    @Test(arguments: [
        ("https://api-tag-pr-76.up.railway.app", "PR 76"),
        ("https://api-pr-98122a-76.up.railway.app", "PR 76"),
        ("http://localhost:3000", "this Mac"),
        ("http://127.0.0.1:3000", "this Mac"),
        ("https://staging.example.com", "staging.example.com"),
    ])
    func namesTestEnvironments(origin: String, name: String) throws {
        #expect(try #require(APIEnvironment(origin: origin)).testName == name)
    }

    @Test func productionHasNoTestName() {
        #expect(APIEnvironment.production.testName == nil)
    }

    @Test(arguments: [(200, .available), (404, .gone), (502, .unreachable), (nil, .unreachable)] as [(Int?, TestServerStatus)])
    func readsAHealthCheck(statusCode: Int?, expected: TestServerStatus) {
        #expect(TestServerStatus(healthStatusCode: statusCode) == expected)
    }

    @MainActor
    @Test func theShareExtensionFollowsTheAppsEnvironment() throws {
        let item = SharedKeychainItem(service: "environment-test-\(UUID().uuidString)", account: "current")
        defer { item.delete() }
        #expect(APIEnvironment.sharedByApp(in: item) == .production)
        let test = try #require(APIEnvironment(origin: "http://localhost:3000"))
        test.shareWithExtension(in: item)
        #expect(APIEnvironment.sharedByApp(in: item) == test)
        APIEnvironment.production.shareWithExtension(in: item)
        #expect(APIEnvironment.sharedByApp(in: item) == .production)
    }

    @MainActor
    @Test func switchingBackFindsEachAccountStillSignedIn() throws {
        let defaults = defaults(nil)
        let first = try #require(APIEnvironment(origin: "https://first-\(UUID().uuidString).example"))
        let second = try #require(APIEnvironment(origin: "https://second-\(UUID().uuidString).example"))
        let api = APIStore(defaults: defaults, launchArguments: [:])
        defer {
            for environment in [first, second] {
                KeychainTokenStore(origin: environment.baseURL).delete()
            }
        }
        api.switchTo(first)
        try api.tokens.save("first-token")
        api.switchTo(second)
        #expect(api.tokens.read() == nil)
        try api.tokens.save("second-token")

        api.switchTo(first)
        #expect(api.tokens.read() == "first-token")
        api.switchTo(second)
        #expect(api.tokens.read() == "second-token")

        let relaunched = APIStore(defaults: defaults, launchArguments: [:])
        #expect(relaunched.environment == second)
        #expect(relaunched.tokens.read() == "second-token")
        let started = APIStore(defaults: defaults, launchArguments: ["apiBaseURL": first.baseURL.absoluteString])
        #expect(started.tokens.read() == "first-token")
    }

    @Test(arguments: [
        ("api-tag-pr-12.up.railway.app", "https://api-tag-pr-12.up.railway.app"),
        ("  https://api-tag-pr-12.up.railway.app/v1/health?x=1  ", "https://api-tag-pr-12.up.railway.app"),
        ("http://localhost:3000", "http://localhost:3000"),
        ("HTTPS://API-Tag-PR-12.up.railway.app", "https://api-tag-pr-12.up.railway.app"),
    ])
    func parsesOrigins(input: String, expected: String) {
        #expect(APIEnvironment.parseOrigin(input)?.absoluteString == expected)
    }

    @Test(arguments: ["", "   ", "ftp://example.com", "https://"])
    func rejectsInvalidOrigins(input: String) {
        #expect(APIEnvironment.parseOrigin(input) == nil)
    }
}
