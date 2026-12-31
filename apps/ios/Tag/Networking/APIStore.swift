import APIClient
import Foundation
import Observation

/// Owns the API client and session token store for the current ``APIEnvironment``, and rebuilds both when the environment changes.
@MainActor
@Observable
final class APIStore {
    private(set) var environment: APIEnvironment
    private(set) var client: Client
    /// The bearer token for this environment, which the client sends on every request.
    private(set) var tokens: any SessionTokenStore

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let rejections = TokenRejections()

    /// Told the bearer token any request was answered `401` with, so the session can be forgotten.
    var onTokenRejected: ((String) -> Void)? {
        get { rejections.handler }
        set { rejections.handler = newValue }
    }

    /// - Parameters:
    ///   - defaults: Where a debug build remembers its environment.
    ///   - launchArguments: The app's launch arguments, which can name a debug build's environment.
    init(
        defaults: UserDefaults = .standard,
        launchArguments: [String: Any] = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    ) {
        self.defaults = defaults
        let environment = APIEnvironment.resolve(from: defaults, launchArguments: launchArguments)
        self.environment = environment
        (tokens, client) = Self.connect(to: environment, rejections: rejections)
    }

    private static func connect(to environment: APIEnvironment, rejections: TokenRejections) -> (any SessionTokenStore, Client) {
        let tokens = tokenStore(for: environment.baseURL)
        let client = TagAPI.client(
            serverURL: environment.baseURL,
            tokenProvider: { tokens.read() },
            onTokenRejected: { token in await rejections.reject(token) }
        )
        return (tokens, client)
    }

    private static func tokenStore(for origin: URL) -> any SessionTokenStore {
        #if DEBUG && targetEnvironment(simulator)
        if let launched = LaunchTokenStore(origin: origin) {
            return launched
        }
        if let kept = LaunchTokenStore.takeToken(for: origin, from: LaunchTokenStore.keptHandoffFile) {
            try? KeychainTokenStore(origin: origin).save(kept)
        }
        #endif
        return KeychainTokenStore(origin: origin)
    }

    #if DEBUG
    /// Switches to another environment, remembers the choice and rebuilds the client.
    ///
    /// - Parameter environment: The environment to use from now on.
    func switchTo(_ environment: APIEnvironment) {
        environment.remember(in: defaults)
        self.environment = environment
        (tokens, client) = Self.connect(to: environment, rejections: rejections)
    }
    #endif
}

@MainActor
private final class TokenRejections {
    var handler: ((String) -> Void)?

    func reject(_ token: String) {
        handler?(token)
    }
}
