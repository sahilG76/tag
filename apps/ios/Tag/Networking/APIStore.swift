import APIClient
import Foundation
import Observation

/// Owns the API client for the current ``APIEnvironment`` and rebuilds it when the environment changes.
@MainActor
@Observable
final class APIStore {
    private(set) var environment: APIEnvironment
    private(set) var client: Client

    @ObservationIgnored private let defaults: UserDefaults

    /// - Parameter defaults: Where a debug build's environment override is stored.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let environment = APIEnvironment.resolve(from: defaults)
        self.environment = environment
        self.client = TagAPI.client(serverURL: environment.baseURL)
    }

    #if DEBUG
    /// Switches to another environment, stores the choice and rebuilds the client.
    ///
    /// - Parameter environment: The environment to use from now on.
    func switchTo(_ environment: APIEnvironment) {
        switch environment {
        case .production: defaults.removeObject(forKey: APIEnvironment.overrideKey)
        case .custom(let url): defaults.set(url.absoluteString, forKey: APIEnvironment.overrideKey)
        }
        self.environment = environment
        client = TagAPI.client(serverURL: environment.baseURL)
    }
    #endif
}
