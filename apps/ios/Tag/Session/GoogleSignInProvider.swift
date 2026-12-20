import GoogleSignIn
import Security
import UIKit

/// Sign in with Google through the GoogleSignIn SDK, configured by the `GIDClientID` Info.plist key.
enum GoogleSignInProvider {
    /// Presents Google's sign-in and returns its ID token with the nonce signed into it.
    ///
    /// The SDK's own Google session is cleared afterwards: Tag keeps only its own session.
    ///
    /// - Returns: The credential, or `nil` when the person cancels.
    /// - Throws: `GIDSignInError` or ``SignInError/missingToken`` when Google returns no ID token.
    static func credential() async throws -> ProviderCredential? {
        guard let presenter = UIApplication.shared.topViewController else { throw SignInError.unexpectedResponse }
        let nonce = randomNonce()
        defer { GIDSignIn.sharedInstance.signOut() }
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(
                withPresenting: presenter, hint: nil, additionalScopes: nil, nonce: nonce
            )
            guard let idToken = result.user.idToken?.tokenString else { throw SignInError.missingToken }
            return ProviderCredential(provider: .google, idToken: idToken, nonce: nonce)
        } catch let error as GIDSignInError where error.code == .canceled {
            return nil
        }
    }

    /// Passes Google's redirect back to the SDK.
    ///
    /// - Parameter url: A URL the app was opened with.
    /// - Returns: Whether the URL was Google's.
    @discardableResult
    static func handle(_ url: URL) -> Bool {
        GIDSignIn.sharedInstance.handle(url)
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private extension UIApplication {
    var topViewController: UIViewController? {
        let window = connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
