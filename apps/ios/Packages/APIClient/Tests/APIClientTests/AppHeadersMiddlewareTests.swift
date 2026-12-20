import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import APIClient

private actor RecordingTransport: ClientTransport {
    private(set) var requests: [HTTPRequest] = []
    private let status: HTTPResponse.Status

    init(status: HTTPResponse.Status = .noContent) {
        self.status = status
    }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        requests.append(request)
        return (HTTPResponse(status: status), nil)
    }
}

private let serverURL = URL(string: "http://api.test")!

private actor RejectedTokens {
    private(set) var tokens: [String] = []
    func append(_ token: String) { tokens.append(token) }
}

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

    @Test func reportsTheTokenTheAPIRejects() async throws {
        let rejected = RejectedTokens()
        let client = TagAPI.client(
            serverURL: serverURL,
            tokenProvider: { "expired" },
            onTokenRejected: { await rejected.append($0) },
            transport: RecordingTransport(status: .unauthorized)
        )

        _ = try? await client.getMe()

        #expect(await rejected.tokens == ["expired"])
    }

    @Test func reportsNothingWithoutATokenOrWithoutA401() async throws {
        let rejected = RejectedTokens()
        let signedOut = TagAPI.client(
            serverURL: serverURL,
            onTokenRejected: { await rejected.append($0) },
            transport: RecordingTransport(status: .unauthorized)
        )
        let failing = TagAPI.client(
            serverURL: serverURL,
            tokenProvider: { "valid" },
            onTokenRejected: { await rejected.append($0) },
            transport: RecordingTransport(status: .internalServerError)
        )

        _ = try? await signedOut.getMe()
        _ = try? await failing.getMe()

        #expect(await rejected.tokens.isEmpty)
    }
}
