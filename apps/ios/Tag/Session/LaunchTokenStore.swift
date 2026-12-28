#if DEBUG && targetEnvironment(simulator)
import Foundation
import Synchronization

/// Keeps the session `scripts/verify-ios --signed-in-as` launches the app with, in memory until the app quits.
///
/// The Keychain is neither read nor written, so a sign-in already on the simulator is there at the next launch.
nonisolated final class LaunchTokenStore: SessionTokenStore {
    /// Where the script leaves the bearer token before it launches the app.
    static let handoffFile = URL.temporaryDirectory.appending(path: "verify-ios-session")

    private let token: Mutex<String?>

    /// Takes the token out of its file, which is deleted. Fails without a token, or when the API isn't on this Mac.
    ///
    /// - Parameters:
    ///   - origin: The API origin the app starts with.
    ///   - file: The file holding the token.
    init?(origin: URL, file: URL = handoffFile) {
        guard let token = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file)
        guard ["localhost", "127.0.0.1"].contains(origin.host()), !token.isEmpty else { return nil }
        self.token = Mutex(token)
    }

    func read() -> String? {
        token.withLock { $0 }
    }

    func save(_ token: String) {
        self.token.withLock { $0 = token }
    }

    func delete() {
        token.withLock { $0 = nil }
    }
}
#endif
