import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import APIClient

private actor RecordingTransport: ClientTransport {
    private(set) var requests: [HTTPRequest] = []

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        requests.append(request)
        return (HTTPResponse(status: .noContent), nil)
    }
}

private let serverURL = URL(string: "http://api.test")!

@Suite struct AppHeadersMiddlewareTests {
    @Test func sendsAppVersionAndNoAuthorizationWithoutToken() async throws {
        let transport = RecordingTransport()
        let client = TagAPI.client(serverURL: serverURL, appVersion: "1.2.0", transport: transport)

        _ = try? await client.getHealth()

        let request = try #require(await transport.requests.first)
        #expect(request.headerFields[AppHeadersMiddleware.appVersionField] == "1.2.0")
        #expect(request.headerFields[.authorization] == nil)
    }

    @Test func sendsBearerTokenFromProvider() async throws {
        let transport = RecordingTransport()
        let client = TagAPI.client(
            serverURL: serverURL,
            appVersion: "1.2.0",
            tokenProvider: { "session-token" },
            transport: transport
        )

        _ = try? await client.getHealth()

        let request = try #require(await transport.requests.first)
        #expect(request.headerFields[.authorization] == "Bearer session-token")
    }

    @Test func omitsAppVersionWhenUnknown() async throws {
        let transport = RecordingTransport()
        let client = TagAPI.client(serverURL: serverURL, appVersion: nil, transport: transport)

        _ = try? await client.getHealth()

        let request = try #require(await transport.requests.first)
        #expect(request.headerFields[AppHeadersMiddleware.appVersionField] == nil)
    }
}
