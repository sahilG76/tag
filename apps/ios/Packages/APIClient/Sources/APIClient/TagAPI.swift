import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

/// Builds the generated ``Client`` for the Tag API.
public enum TagAPI {
    /// The app's marketing version (`CFBundleShortVersionString`), or `nil` outside an app bundle.
    public static var bundleAppVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// Creates a client that sends `X-App-Version` and the bearer token on every request.
    ///
    /// - Parameters:
    ///   - serverURL: The API origin, e.g. `https://api.example.com`.
    ///   - appVersion: Sent as `X-App-Version`. Defaults to ``bundleAppVersion``.
    ///   - tokenProvider: Returns the bearer token. Defaults to no token until sign-in exists.
    ///   - transport: Defaults to a `URLSession` transport.
    /// - Returns: The generated client.
    public static func client(
        serverURL: URL,
        appVersion: String? = bundleAppVersion,
        tokenProvider: @escaping TokenProvider = { nil },
        transport: any ClientTransport = URLSessionTransport()
    ) -> Client {
        Client(
            serverURL: serverURL,
            transport: transport,
            middlewares: [AppHeadersMiddleware(appVersion: appVersion, tokenProvider: tokenProvider)]
        )
    }
}
