import Foundation
import Testing

@testable import Tag

struct AppConfigurationTests {
    private let key = "SentryDSN"
    private let dsn = "https://key@o1.ingest.us.sentry.io/1"

    @Test func readsTheKeyFromInfoPlist() {
        #expect(AppConfiguration.serviceKey(key, in: [key: dsn], environment: [:]) == dsn)
    }

    @Test func isNilWhenMissingOrEmpty() {
        #expect(AppConfiguration.serviceKey(key, in: [:], environment: [:]) == nil)
        #expect(AppConfiguration.serviceKey(key, in: [key: ""], environment: [:]) == nil)
    }

    @Test func isNilUnderXCTest() {
        let environment = ["XCTestConfigurationFilePath": "/tmp/Tag.xctestconfiguration"]
        #expect(AppConfiguration.serviceKey(key, in: [key: dsn], environment: environment) == nil)
    }

    @Test func runsAnimationsAtThePhonesFullFrameRate() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool == true)
    }
}
