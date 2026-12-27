import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

/// Builds the generated ``Client`` for the Tag API.
public enum TagAPI {
    /// The session every API request goes through, with or without the generated client. It never stores or sends
    /// cookies: the app signs in with its bearer token only, and the API refuses a sign-in or sign-out that carries a
    /// cookie without an `Origin`.
    public static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }()

    /// The app's marketing version (`CFBundleShortVersionString`), or `nil` outside an app bundle.
    public static var bundleAppVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// Creates a client that sends `X-App-Version` and the bearer token on every request.
    ///
    /// - Parameters:
    ///   - serverURL: The API origin, e.g. `https://api.example.com`.
    ///   - appVersion: Sent as `X-App-Version`. Defaults to ``bundleAppVersion``.
    ///   - tokenProvider: Returns the bearer token. Defaults to no token.
    ///   - onTokenRejected: Called with the token when the API answers `401` to a request that sent it.
    ///   - transport: Defaults to a transport on ``session``.
    /// - Returns: The generated client.
    public static func client(
        serverURL: URL,
        appVersion: String? = bundleAppVersion,
        tokenProvider: @escaping TokenProvider = { nil },
        onTokenRejected: @escaping TokenRejectionHandler = { _ in },
        transport: any ClientTransport = URLSessionTransport(configuration: .init(session: session))
    ) -> Client {
        Client(
            serverURL: serverURL,
            configuration: Configuration(dateTranscoder: APIDateTranscoder()),
            transport: transport,
            middlewares: [AppHeadersMiddleware(appVersion: appVersion, tokenProvider: tokenProvider, onTokenRejected: onTokenRejected)]
        )
    }
}

/// Reads the API's dates with or without fractional seconds, such as JavaScript's `toISOString()`, and writes them with milliseconds.
struct APIDateTranscoder: DateTranscoder {
    private static let fractional = ISO8601DateTranscoder.iso8601WithFractionalSeconds
    private static let whole = ISO8601DateTranscoder.iso8601

    func encode(_ date: Date) throws -> String {
        try Self.fractional.encode(date)
    }

    func decode(_ dateString: String) throws -> Date {
        do {
            return try Self.fractional.decode(dateString)
        } catch {
            return try Self.whole.decode(dateString)
        }
    }
}
