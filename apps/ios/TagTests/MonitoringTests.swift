import Testing

@testable import Tag

struct MonitoringTests {
    private let dsn = "https://key@o1.ingest.us.sentry.io/1"

    @Test func usesTheDSNFromInfoPlist() {
        #expect(Monitoring.dsn(in: [Monitoring.dsnKey: dsn], environment: [:]) == dsn)
    }

    @Test func staysOffWithoutADSN() {
        #expect(Monitoring.dsn(in: [:], environment: [:]) == nil)
        #expect(Monitoring.dsn(in: [Monitoring.dsnKey: ""], environment: [:]) == nil)
    }

    @Test func staysOffUnderXCTest() {
        let environment = ["XCTestConfigurationFilePath": "/tmp/Tag.xctestconfiguration"]
        #expect(Monitoring.dsn(in: [Monitoring.dsnKey: dsn], environment: environment) == nil)
    }
}
