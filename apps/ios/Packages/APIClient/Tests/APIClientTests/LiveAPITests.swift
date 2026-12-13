import Foundation
import Testing

@testable import APIClient

private let apiURL = ProcessInfo.processInfo.environment["API_URL"].flatMap(URL.init(string:))

@Suite(.enabled(if: apiURL != nil, "Set API_URL to a running API, e.g. http://localhost:3000"))
struct LiveAPITests {
    @Test func getsHealth() async throws {
        let client = TagAPI.client(serverURL: try #require(apiURL), appVersion: "1.0.0")

        let health = try await client.getHealth().ok.body.json

        #expect(health.status == .ok)
        #expect(health.db == .ok)
    }

    @Test func decodesMalformedAppVersionAsTypedBadRequest() async throws {
        let client = TagAPI.client(serverURL: try #require(apiURL), appVersion: "not-a-version")

        let body = try await client.getHealth().badRequest.body.json

        guard case .invalidAppVersion = body else {
            Issue.record("expected invalid_app_version, got \(body)")
            return
        }
    }
}
