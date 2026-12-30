import APIClient
import Foundation

/// An ID token from Apple or Google, ready to exchange for a Tag session.
struct ProviderCredential: Equatable, Sendable {
    /// The provider names Better Auth accepts at `POST /api/auth/sign-in/social`.
    enum Provider: String, Sendable {
        case google
    }

    let provider: Provider
    let idToken: String
    /// The raw nonce the provider signed into the ID token.
    let nonce: String
}

/// The signed-in user as `GET /v1/me` answers, or `unauthorized` when the stored session is no longer valid.
enum CurrentUser: Equatable, Sendable {
    case user(id: UUID, onboardingStep: Components.Schemas.OnboardingStep)
    case unauthorized
}

/// What `DELETE /v1/me` answered.
enum AccountDeletion: Equatable, Sendable {
    /// The account and its session are gone.
    case deleted
    /// The session was no longer valid.
    case unauthorized
    /// The API kept the account, e.g. `500 apple_misconfigured` or `503 photo_unavailable`.
    case refused
}

/// The server calls a ``SessionModel`` makes.
@MainActor
protocol SessionBackend {
    /// Where the session token is kept for the current API environment.
    var tokens: any SessionTokenStore { get }
    /// Exchanges a provider's ID token for a bearer token.
    ///
    /// - Parameter credential: The provider's ID token and nonce.
    /// - Returns: The bearer token from the `set-auth-token` header.
    /// - Throws: ``SignInError`` when the API refuses the token, or a transport error.
    func exchange(_ credential: ProviderCredential) async throws -> String
    /// Fetches the signed-in user with the stored token.
    ///
    /// - Throws: A transport error or an unexpected response.
    func currentUser() async throws -> CurrentUser
    /// Whether the signed-in user has any friends.
    ///
    /// - Throws: A transport error or an unexpected response.
    func hasFriends() async throws -> Bool
    /// Ends a session on the server.
    ///
    /// - Parameter token: The bearer token of the session to end.
    /// - Throws: A transport error or a refusal; the device forgets the session either way.
    func signOut(token: String) async throws
    /// Deletes the signed-in account and everything that belongs to it.
    ///
    /// - Throws: A transport error or an undocumented response.
    func deleteAccount() async throws -> AccountDeletion
}

/// Why the API didn't return a session for an ID token.
enum SignInError: Error, Equatable {
    case rejected(status: Int)
    case missingToken
    case unexpectedResponse
}

/// The live ``SessionBackend``: Better Auth's sign-in endpoint and `GET /v1/me` on the current ``APIStore`` environment.
struct APISessionBackend: SessionBackend {
    let api: APIStore

    var tokens: any SessionTokenStore { api.tokens }

    func exchange(_ credential: ProviderCredential) async throws -> String {
        var request = URLRequest(url: api.environment.baseURL.appending(path: "api/auth/sign-in/social"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let version = TagAPI.bundleAppVersion {
            request.setValue(version, forHTTPHeaderField: AppHeadersMiddleware.appVersionField.rawName)
        }
        request.httpBody = try JSONEncoder().encode(SocialSignInBody(credential))
        let (_, response) = try await TagAPI.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SignInError.unexpectedResponse }
        guard http.statusCode == 200 else { throw SignInError.rejected(status: http.statusCode) }
        guard let token = http.value(forHTTPHeaderField: "set-auth-token"), !token.isEmpty else {
            throw SignInError.missingToken
        }
        return token
    }

    func currentUser() async throws -> CurrentUser {
        switch try await api.client.getMe() {
        case .ok(let ok):
            let me = try ok.body.json
            guard let id = UUID(uuidString: me.id) else { throw SignInError.unexpectedResponse }
            return .user(id: id, onboardingStep: me.onboardingStep)
        case .unauthorized:
            return .unauthorized
        default:
            throw SignInError.unexpectedResponse
        }
    }

    func hasFriends() async throws -> Bool {
        try await !APIFriendsBackend(client: api.client).friends().isEmpty
    }

    func signOut(token: String) async throws {
        var request = URLRequest(url: api.environment.baseURL.appending(path: "api/auth/sign-out"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let version = TagAPI.bundleAppVersion {
            request.setValue(version, forHTTPHeaderField: AppHeadersMiddleware.appVersionField.rawName)
        }
        request.httpBody = Data("{}".utf8)
        let (_, response) = try await TagAPI.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SignInError.unexpectedResponse }
    }

    func deleteAccount() async throws -> AccountDeletion {
        switch try await api.client.deleteMe() {
        case .noContent:
            return .deleted
        case .unauthorized:
            return .unauthorized
        case .internalServerError, .serviceUnavailable:
            return .refused
        default:
            throw SignInError.unexpectedResponse
        }
    }
}

private struct SocialSignInBody: Encodable {
    struct IDToken: Encodable {
        let token: String
        let nonce: String
    }

    let provider: String
    let idToken: IDToken

    init(_ credential: ProviderCredential) {
        provider = credential.provider.rawValue
        idToken = IDToken(token: credential.idToken, nonce: credential.nonce)
    }
}
