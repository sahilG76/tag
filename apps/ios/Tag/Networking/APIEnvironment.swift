import Foundation

/// Which API the app talks to: production, or a PR environment's URL in debug builds.
enum APIEnvironment: Equatable, Sendable {
    case production
    case custom(URL)

    /// The production API origin.
    static let productionURL = URL(string: "https://api-production-b876792d.up.railway.app")!

    /// The `UserDefaults` key holding a PR environment's origin. A `-apiBaseURL <url>` launch argument overrides it.
    static let overrideKey = "apiBaseURL"

    /// The API origin requests go to.
    var baseURL: URL {
        switch self {
        case .production: Self.productionURL
        case .custom(let url): url
        }
    }

    /// Resolves the environment from a stored override. Release builds ignore it and always use production.
    ///
    /// - Parameter defaults: Where the override is stored.
    /// - Returns: `.custom` for a valid `http(s)` override in a debug build, otherwise `.production`.
    static func resolve(from defaults: UserDefaults) -> APIEnvironment {
        #if DEBUG
        guard let stored = defaults.string(forKey: overrideKey), let url = parseOrigin(stored) else {
            return .production
        }
        return url == productionURL ? .production : .custom(url)
        #else
        return .production
        #endif
    }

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
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }
}
