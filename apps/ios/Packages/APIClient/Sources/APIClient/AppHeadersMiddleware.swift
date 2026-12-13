import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Supplies the bearer token for API requests, or `nil` when there is no signed-in session.
public typealias TokenProvider = @Sendable () async throws -> String?

/// Adds `X-App-Version` and, when a token is available, `Authorization: Bearer` to every request.
public struct AppHeadersMiddleware: ClientMiddleware {
    /// The header the API reads the app version from.
    public static let appVersionField = HTTPField.Name("X-App-Version")!

    let appVersion: String?
    let tokenProvider: TokenProvider

    /// - Parameters:
    ///   - appVersion: Sent as `X-App-Version`; omitted when `nil`.
    ///   - tokenProvider: Called once per request for the bearer token.
    public init(appVersion: String?, tokenProvider: @escaping TokenProvider) {
        self.appVersion = appVersion
        self.tokenProvider = tokenProvider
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
        if let token = try await tokenProvider() {
            request.headerFields[.authorization] = "Bearer \(token)"
        }
        return try await next(request, body, baseURL)
    }
}
