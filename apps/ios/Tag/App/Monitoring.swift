import Foundation
import SentrySwift

/// Error, crash and performance monitoring through Sentry.
enum Monitoring {
    /// The `Info.plist` key holding the Sentry DSN, set from the `SENTRY_DSN` build setting.
    static let dsnKey = "SentryDSN"

    /// Starts Sentry from the DSN in `Info.plist`. Does nothing when there is no DSN or under XCTest.
    ///
    /// Debug builds report to the `debug` environment and keep every trace; release builds report to `production` and keep one in ten.
    /// The release is the SDK's default, `<bundle id>@<version>+<build>`. No personal details are sent.
    ///
    /// - Parameters:
    ///   - bundle: The bundle whose `Info.plist` holds the DSN.
    ///   - environment: The process environment, checked for XCTest.
    static func start(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let dsn = AppConfiguration.serviceKey(dsnKey, in: bundle.infoDictionary ?? [:], environment: environment) else { return }
        SentrySDK.start { options in
            options.dsn = dsn
            options.sendDefaultPii = false
            #if DEBUG
            options.environment = "debug"
            options.tracesSampleRate = 1.0
            #else
            options.environment = "production"
            options.tracesSampleRate = 0.1
            #endif
        }
    }
}
