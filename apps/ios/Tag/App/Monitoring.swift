import Foundation
import SentrySwift

/// Error, crash and performance monitoring through Sentry.
enum Monitoring {
    /// The `Info.plist` key holding the Sentry DSN, set from the `SENTRY_DSN` build setting.
    static let dsnKey = "SentryDSN"

    /// Starts Sentry from the DSN in `Info.plist`. Does nothing when the DSN is empty.
    ///
    /// Debug builds report to the `debug` environment and keep every trace; release builds report to `production` and keep one in ten.
    /// The release is the SDK's default, `<bundle id>@<version>+<build>`. No personal details are sent.
    ///
    /// - Parameter bundle: The bundle whose `Info.plist` holds the DSN.
    static func start(bundle: Bundle = .main) {
        guard let dsn = bundle.object(forInfoDictionaryKey: dsnKey) as? String, !dsn.isEmpty else { return }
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
