import Foundation

/// Values the build puts in `Info.plist` for third-party services.
enum AppConfiguration {
    /// Reads a service key from `Info.plist`.
    ///
    /// - Parameters:
    ///   - key: The `Info.plist` key, e.g. `SentryDSN`.
    ///   - infoDictionary: The app's `Info.plist` values.
    ///   - environment: The process environment.
    /// - Returns: The value, or `nil` when it is missing or empty, or when XCTest hosts the app, so test runs never report.
    static func serviceKey(_ key: String, in infoDictionary: [String: Any], environment: [String: String]) -> String? {
        guard environment["XCTestConfigurationFilePath"] == nil,
              let value = infoDictionary[key] as? String, !value.isEmpty
        else { return nil }
        return value
    }
}
