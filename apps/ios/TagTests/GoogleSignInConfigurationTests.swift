import Foundation
import Testing

struct GoogleSignInConfigurationTests {
    private let info = Bundle.main.infoDictionary ?? [:]

    @Test func infoPlistHasTheIOSClientID() throws {
        let clientID = try #require(info["GIDClientID"] as? String)
        #expect(clientID.hasSuffix(".apps.googleusercontent.com"))
    }

    @Test func registersTheReversedClientIDAsAURLScheme() throws {
        let clientID = try #require(info["GIDClientID"] as? String)
        let reversed = clientID.split(separator: ".").reversed().joined(separator: ".")
        let types = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes.contains(reversed))
    }
}
