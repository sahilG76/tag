import APIClient
import Foundation
import Testing

@testable import Tag

private final class MemoryTokenStore: SessionTokenStore, @unchecked Sendable {
    var token: String?
    init(token: String? = nil) { self.token = token }
    func read() -> String? { token }
    func save(_ token: String) throws { self.token = token }
    func delete() { token = nil }
}

private struct BackendFailure: Error {}

@MainActor
private final class FakeBackend: SessionBackend {
    let store: MemoryTokenStore
    var tokens: any SessionTokenStore { store }
    var exchangeResult: Result<String, any Error> = .success("bearer")
    var currentUserResult: Result<CurrentUser, any Error>
    private(set) var exchanged: [ProviderCredential] = []

    init(token: String? = nil, currentUser: Result<CurrentUser, any Error> = .success(.unauthorized)) {
        store = MemoryTokenStore(token: token)
        currentUserResult = currentUser
    }

    func exchange(_ credential: ProviderCredential) async throws -> String {
        exchanged.append(credential)
        return try exchangeResult.get()
    }

    func currentUser() async throws -> CurrentUser {
        try currentUserResult.get()
    }
}

@MainActor
struct SessionModelTests {
    private let userID = UUID()
    private let credential = ProviderCredential(provider: .google, idToken: "id-token", nonce: "nonce")

    @Test func restoresToWelcomeWithoutAStoredSession() async {
        let model = SessionModel(backend: FakeBackend(), identify: { _ in })
        await model.restore()
        #expect(model.phase == .signedOut)
    }

    @Test func restoresToTheStepTheAPIReturns() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .taste)))
        var identified: UUID?
        let model = SessionModel(backend: backend, identify: { identified = $0 })
        await model.restore()
        #expect(model.phase == .signedIn(onboardingStep: .taste))
        #expect(identified == userID)
    }

    @Test func forgetsASessionTheAPIRejects() async {
        let backend = FakeBackend(token: "expired", currentUser: .success(.unauthorized))
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.restore()
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
    }

    @Test func keepsTheSessionWhenTheAPIIsUnreachable() async {
        let backend = FakeBackend(token: "bearer", currentUser: .failure(URLError(.notConnectedToInternet)))
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.restore()
        #expect(model.phase == .unreachable)
        #expect(backend.store.token == "bearer")
    }

    @Test func signInStoresTheTokenAndRoutesToTheFirstStep() async {
        let backend = FakeBackend(currentUser: .success(.user(id: userID, onboardingStep: .profile)))
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.signIn { credential }
        #expect(backend.exchanged == [credential])
        #expect(backend.store.token == "bearer")
        #expect(model.phase == .signedIn(onboardingStep: .profile))
        #expect(model.signInError == nil)
        #expect(!model.isSigningIn)
    }

    @Test func cancellingSignInStaysOnWelcomeWithoutAnError() async {
        let backend = FakeBackend()
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.restore()
        await model.signIn { nil }
        #expect(model.phase == .signedOut)
        #expect(model.signInError == nil)
        #expect(backend.exchanged.isEmpty)
    }

    @Test func aRejectedIDTokenShowsTheInlineError() async {
        let backend = FakeBackend()
        backend.exchangeResult = .failure(SignInError.rejected(status: 401))
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.restore()
        await model.signIn { credential }
        #expect(model.phase == .signedOut)
        #expect(model.signInError == SessionModel.signInFailedMessage)
        #expect(backend.store.token == nil)
    }

    @Test func failingToLoadTheUserAfterSignInSignsOutWithTheInlineError() async {
        let backend = FakeBackend(currentUser: .failure(BackendFailure()))
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.signIn { credential }
        #expect(model.phase == .signedOut)
        #expect(model.signInError == SessionModel.signInFailedMessage)
        #expect(backend.store.token == nil)
    }

    @Test func aNewAttemptClearsTheLastError() async {
        let backend = FakeBackend()
        backend.exchangeResult = .failure(SignInError.missingToken)
        let model = SessionModel(backend: backend, identify: { _ in })
        await model.signIn { credential }
        #expect(model.signInError != nil)
        await model.signIn { nil }
        #expect(model.signInError == nil)
    }
}

struct KeychainTokenStoreTests {
    private let store = KeychainTokenStore(origin: URL(string: "https://keychain-test-\(UUID().uuidString).invalid")!)

    @Test func savesReplacesAndDeletesTheToken() throws {
        defer { store.delete() }
        #expect(store.read() == nil)
        try store.save("first")
        try store.save("second")
        #expect(store.read() == "second")
        store.delete()
        #expect(store.read() == nil)
    }

    @Test func keepsEachOriginsTokenApart() throws {
        let other = KeychainTokenStore(origin: URL(string: "https://keychain-test-\(UUID().uuidString).invalid")!)
        defer {
            store.delete()
            other.delete()
        }
        try store.save("token")
        #expect(other.read() == nil)
    }
}
