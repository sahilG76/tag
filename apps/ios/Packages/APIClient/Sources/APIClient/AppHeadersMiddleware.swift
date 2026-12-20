import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Supplies the bearer token for API requests, or `nil` when there is no signed-in session.
public typealias TokenProvider = @Sendable () async throws -> String?

/// Told which bearer token the API answered `401` to, so the app can forget that session.
public typealias TokenRejectionHandler = @Sendable (String) async -> Void

/// Adds `X-App-Version` and, when a token is available, `Authorization: Bearer` to every request, and reports a
/// `401` answered to a request that carried a token.
public struct AppHeadersMiddleware: ClientMiddleware {
    /// The header the API reads the app version from.
    public static let appVersionField = HTTPField.Name("X-App-Version")!

    let appVersion: String?
    let tokenProvider: TokenProvider
    let onTokenRejected: TokenRejectionHandler

    /// - Parameters:
    ///   - appVersion: Sent as `X-App-Version`; omitted when `nil`.
    ///   - tokenProvider: Called once per request for the bearer token.
    ///   - onTokenRejected: Called with the token when the API answers `401` to a request that sent one.
    public init(appVersion: String?, tokenProvider: @escaping TokenProvider, onTokenRejected: @escaping TokenRejectionHandler = { _ in }) {
        self.appVersion = appVersion
        self.tokenProvider = tokenProvider
        self.onTokenRejected = onTokenRejected
    }

    public func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        if let appVersion {
            request.headerFields[Self.appVersionField] = appVersion
        }
        let token = try await tokenProvider()
        if let token {
            request.headerFields[.authorization] = "Bearer \(token)"
        }
        let (response, responseBody) = try await next(request, body, baseURL)
        if response.status == .unauthorized, let token {
            await onTokenRejected(token)
        }
        return (response, responseBody)
    }
}
