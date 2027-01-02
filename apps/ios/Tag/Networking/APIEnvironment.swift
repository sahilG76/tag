import Foundation

/// Which API the app talks to: production, or a PR environment's URL in debug builds.
enum APIEnvironment: Equatable, Sendable {
    case production
    case custom(URL)

    /// The production API origin.
    static let productionURL = URL(string: "https://api-production-b876792d.up.railway.app")!

    /// The API origin requests go to.
    var baseURL: URL {
        switch self {
        case .production: Self.productionURL
        case .custom(let url): url
        }
    }

    /// Decides the environment at launch. Release builds always use production.
    ///
    /// In a debug build an explicit `-apiBaseURL <url>` launch argument wins and is remembered for later launches.
    /// Without one, the app keeps the remembered environment.
    ///
    /// - Parameters:
    ///   - defaults: Where the environment is remembered.
    ///   - launchArguments: The launch arguments, as `UserDefaults.argumentDomain` parses them.
    /// - Returns: The environment to start with.
    static func resolve(from defaults: UserDefaults, launchArguments: [String: Any]) -> APIEnvironment {
        #if DEBUG
        if let argument = launchArguments[overrideKey] as? String, let environment = APIEnvironment(origin: argument) {
            environment.remember(in: defaults)
            return environment
        }
        return defaults.string(forKey: overrideKey).flatMap(APIEnvironment.init(origin:)) ?? .production
        #else
        return .production
        #endif
    }

    /// The environment the share extension uses: the app's current one. Release builds always use production.
    ///
    /// - Parameter item: The Keychain item the app leaves its environment in.
    static func sharedByApp(in item: SharedKeychainItem = sharedItem) -> APIEnvironment {
        #if DEBUG
        return item.read().flatMap(APIEnvironment.init(origin:)) ?? .production
        #else
        return .production
        #endif
    }

    /// The Keychain item a debug build leaves its environment in for the share extension.
    static let sharedItem = SharedKeychainItem(service: "com.sahbuilds.tag.environment", account: "current")

    #if DEBUG
    /// Tells the share extension to use this environment. Production clears what was shared.
    ///
    /// - Parameter item: The Keychain item the extension reads.
    func shareWithExtension(in item: SharedKeychainItem = sharedItem) {
        switch self {
        case .production: item.delete()
        case .custom(let url): try? item.save(url.absoluteString)
        }
    }

    /// The launch argument naming an API origin, and the `UserDefaults` key it is remembered under.
    static let overrideKey = "apiBaseURL"

    /// The environment at an address, or `nil` when it isn't a valid `http(s)` one.
    ///
    /// - Parameter origin: A URL or host, as ``parseOrigin(_:)`` accepts.
    init?(origin: String) {
        guard let url = Self.parseOrigin(origin) else { return nil }
        self = url == Self.productionURL ? .production : .custom(url)
    }

    /// Keeps this environment for later launches. Production clears what was remembered.
    ///
    /// - Parameter defaults: Where the environment is remembered.
    func remember(in defaults: UserDefaults) {
        switch self {
        case .production: defaults.removeObject(forKey: Self.overrideKey)
        case .custom(let url): defaults.set(url.absoluteString, forKey: Self.overrideKey)
        }
    }

    /// The test environment's short name: `PR 76`, `this Mac`, or its host. `nil` for production.
    var testName: String? {
        guard case .custom(let url) = self, let host = url.host() else { return nil }
        if let match = host.wholeMatch(of: /api-(?:tag-pr|pr-[0-9a-z]+)-(\d+)\.up\.railway\.app/) { return "PR \(match.1)" }
        return ["localhost", "127.0.0.1", "::1"].contains(host) ? "this Mac" : host
    }
    #endif

    /// Parses user input into an API origin, adding `https://` when no scheme is given.
    ///
    /// - Parameter input: A URL or host, e.g. `api-tag-pr-12.up.railway.app`.
    /// - Returns: The origin, or `nil` when it is not a valid `http` or `https` URL with a host.
    static func parseOrigin(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty
        else { return nil }
        components.scheme = scheme
        components.host = host.lowercased()
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }
}
