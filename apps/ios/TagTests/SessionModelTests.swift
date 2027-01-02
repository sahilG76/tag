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
    var signOutResult: Result<Void, any Error> = .success(())
    var deleteResult: Result<AccountDeletion, any Error> = .success(.deleted)
    var friendsAnswer: @MainActor () async throws -> Bool = { false }
    private(set) var exchanged: [ProviderCredential] = []
    private(set) var signedOutTokens: [String] = []
    private(set) var deletions = 0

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

    func hasFriends() async throws -> Bool {
        try await friendsAnswer()
    }

    func signOut(token: String) async throws {
        signedOutTokens.append(token)
        try signOutResult.get()
    }

    func deleteAccount() async throws -> AccountDeletion {
        deletions += 1
        return try deleteResult.get()
    }
}

@MainActor
struct SessionModelTests {
    private let userID = UUID()
    private let credential = ProviderCredential(provider: .google, idToken: "id-token", nonce: "nonce")

    @Test func restoresToWelcomeWithoutAStoredSession() async {
        let model = SessionModel(backend: FakeBackend(), identify: { _ in }, resetAnalytics: {})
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

    @Test(arguments: [true, false])
    func knowsWhetherThereAreFriendsBeforeTheTabsShow(hasFriends: Bool) async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        var phaseWhileAsking: SessionModel.Phase?
        backend.friendsAnswer = {
            try await Task.sleep(for: .milliseconds(20))
            phaseWhileAsking = model.phase
            return hasFriends
        }
        await model.restore()
        #expect(phaseWhileAsking == .restoring)
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(model.hasFriends == hasFriends)
    }

    @Test func aFailedFriendsAnswerStillShowsTheTabs() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        backend.friendsAnswer = { throw URLError(.notConnectedToInternet) }
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(!model.hasFriends)
    }

    @Test(.timeLimit(.minutes(5)))
    func aSlowFriendsAnswerDoesNotHoldTheTabs() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        backend.friendsAnswer = {
            try await Task.sleep(for: .seconds(600))
            return true
        }
        let model = SessionModel(
            backend: backend, friendsWait: .milliseconds(20), identify: { _ in }, resetAnalytics: {}
        )
        await model.restore()
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(!model.hasFriends)
    }

    @Test func tryingAgainAfterBeingOfflineAsksForFriendsAgain() async {
        let backend = FakeBackend(token: "bearer", currentUser: .failure(URLError(.notConnectedToInternet)))
        backend.friendsAnswer = { throw URLError(.notConnectedToInternet) }
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        #expect(model.phase == .unreachable)
        backend.currentUserResult = .success(.user(id: userID, onboardingStep: .done))
        backend.friendsAnswer = { true }
        await model.restore()
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(model.hasFriends)
    }

    @Test func finishingOnboardingDoesNotCountAsHavingFriends() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .friends)))
        backend.friendsAnswer = { true }
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        model.showOnboardingStep(.done)
        #expect(!model.hasFriends)
    }

    @Test func forgetsASessionTheAPIRejects() async {
        let backend = FakeBackend(token: "expired", currentUser: .success(.unauthorized))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
    }

    @Test func keepsTheSessionWhenTheAPIIsUnreachable() async {
        let backend = FakeBackend(token: "bearer", currentUser: .failure(URLError(.notConnectedToInternet)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        #expect(model.phase == .unreachable)
        #expect(backend.store.token == "bearer")
    }

    @Test func signInStoresTheTokenAndRoutesToTheFirstStep() async {
        let backend = FakeBackend(currentUser: .success(.user(id: userID, onboardingStep: .profile)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.signIn { credential }
        #expect(backend.exchanged == [credential])
        #expect(backend.store.token == "bearer")
        #expect(model.phase == .signedIn(onboardingStep: .profile))
        #expect(model.signInError == nil)
        #expect(!model.isSigningIn)
    }

    @Test func cancellingSignInStaysOnWelcomeWithoutAnError() async {
        let backend = FakeBackend()
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        await model.signIn { nil }
        #expect(model.phase == .signedOut)
        #expect(model.signInError == nil)
        #expect(backend.exchanged.isEmpty)
    }

    @Test func aRejectedIDTokenShowsTheInlineError() async {
        let backend = FakeBackend()
        backend.exchangeResult = .failure(SignInError.rejected(status: 401))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        await model.signIn { credential }
        #expect(model.phase == .signedOut)
        #expect(model.signInError == SessionModel.signInFailedMessage)
        #expect(backend.store.token == nil)
    }

    @Test func failingToLoadTheUserAfterSignInKeepsTheSessionToRetry() async {
        let backend = FakeBackend(currentUser: .failure(URLError(.timedOut)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.signIn { credential }
        #expect(model.phase == .unreachable)
        #expect(model.signInError == nil)
        #expect(backend.store.token == "bearer")
    }

    @Test(arguments: [CancellationError() as any Error, URLError(.cancelled)])
    func aCancelledRestoreLeavesThePhaseAndTheSession(error: any Error) async {
        let backend = FakeBackend(token: "bearer", currentUser: .failure(error))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        #expect(model.phase == .restoring)
        #expect(backend.store.token == "bearer")
    }

    @Test func aRestoreCancelledWhileLoadingTheUserLeavesThePhase() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .taste)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        let restore = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.restore()
        }
        await restore.value
        #expect(model.phase == .restoring)
    }

    @Test func aRejectedSessionResetsAnalytics() async {
        let backend = FakeBackend(token: "expired", currentUser: .success(.unauthorized))
        var resets = 0
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: { resets += 1 })
        await model.restore()
        #expect(resets == 1)
    }

    @Test func a401FromAnyRequestForgetsTheStoredSession() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var resets = 0
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: { resets += 1 })
        await model.restore()
        model.tokenRejected("bearer")
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
        #expect(resets == 1)
    }

    @Test func a401ForAnOlderTokenKeepsTheCurrentSession() async {
        let backend = FakeBackend(token: "current", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var resets = 0
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: { resets += 1 })
        await model.restore()
        model.tokenRejected("older")
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(backend.store.token == "current")
        #expect(resets == 0)
    }

    @Test func aNewAttemptClearsTheLastError() async {
        let backend = FakeBackend()
        backend.exchangeResult = .failure(SignInError.missingToken)
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.signIn { credential }
        #expect(model.signInError != nil)
        await model.signIn { nil }
        #expect(model.signInError == nil)
    }

    private func signedIn(
        _ backend: FakeBackend,
        resets: @escaping @MainActor () -> Void = {},
        forgetAccount: @escaping @MainActor (UUID) -> Void = { _ in }
    ) async -> SessionModel {
        let model = SessionModel(
            backend: backend, identify: { _ in }, resetAnalytics: resets, forgetAccount: forgetAccount
        )
        await model.restore()
        return model
    }

    @Test func signOutForgetsTheSessionEndsItOnTheServerAndResetsAnalytics() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var resets = 0
        let model = await signedIn(backend) { resets += 1 }
        await model.signOut()
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
        #expect(backend.signedOutTokens == ["bearer"])
        #expect(resets == 1)
    }

    @Test func signingOutOfMakeYourProfileReturnsToWelcome() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .profile)))
        let model = await signedIn(backend)
        #expect(model.phase == .signedIn(onboardingStep: .profile))
        await model.signOut()
        model.showOnboardingStep(.taste)
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
    }

    @Test func signOutStillSignsOutWhenTheServerCallFails() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        backend.signOutResult = .failure(URLError(.notConnectedToInternet))
        let model = await signedIn(backend)
        await model.signOut()
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
    }

    @Test func deletingTheAccountForgetsTheSessionAndResetsAnalytics() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var resets = 0
        let model = await signedIn(backend) { resets += 1 }
        await model.deleteAccount()
        #expect(backend.deletions == 1)
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
        #expect(model.deleteAccountError == nil)
        #expect(!model.isDeletingAccount)
        #expect(resets == 1)
    }

    @Test(arguments: [
        Result<AccountDeletion, any Error>.success(.refused),
        .failure(URLError(.notConnectedToInternet)),
        .failure(SignInError.unexpectedResponse),
    ])
    func aRefusedDeletionKeepsTheAccountAndShowsTheInlineError(result: Result<AccountDeletion, any Error>) async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var resets = 0
        let model = await signedIn(backend) { resets += 1 }
        backend.deleteResult = result
        await model.deleteAccount()
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(backend.store.token == "bearer")
        #expect(model.deleteAccountError == SessionModel.deleteAccountFailedMessage)
        #expect(resets == 0)
    }

    @Test func onlyDeletingTheAccountForgetsWhatTheDeviceKeepsForIt() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var forgotten: [UUID] = []
        let deleting = await signedIn(backend, forgetAccount: { forgotten.append($0) })
        backend.deleteResult = .success(.refused)
        await deleting.deleteAccount()
        #expect(forgotten.isEmpty)
        backend.deleteResult = .success(.deleted)
        await deleting.deleteAccount()
        #expect(forgotten == [userID])

        backend.store.token = "bearer"
        let signingOut = await signedIn(backend, forgetAccount: { forgotten.append($0) })
        await signingOut.signOut()
        #expect(forgotten == [userID])
    }

    /// Everything that ends a session.
    enum SessionEnd: CaseIterable {
        case signOut, signOutOffline, rejectedToken, rejectedAtLaunch, tokenAlreadyGone
        case deletion, deletionAnswered401, deletionAfterTokenGone
    }

    @Test(arguments: SessionEnd.allCases)
    func everyEndOfASessionForgetsTheStoredProfile(end: SessionEnd) async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        var forgets = 0
        let model = SessionModel(
            backend: backend, identify: { _ in }, resetAnalytics: {}, forgetAccount: { _ in }, forgetProfile: { forgets += 1 }
        )
        await model.restore()
        #expect(forgets == 0)
        switch end {
        case .signOut:
            await model.signOut()
        case .signOutOffline:
            backend.signOutResult = .failure(URLError(.notConnectedToInternet))
            await model.signOut()
        case .rejectedToken:
            model.tokenRejected("bearer")
        case .rejectedAtLaunch:
            backend.currentUserResult = .success(.unauthorized)
            await model.restore()
        case .tokenAlreadyGone:
            backend.store.token = nil
            await model.restore()
        case .deletion:
            await model.deleteAccount()
        case .deletionAnswered401:
            backend.deleteResult = .success(.unauthorized)
            await model.deleteAccount()
        case .deletionAfterTokenGone:
            backend.store.token = nil
            await model.deleteAccount()
        }
        #expect(model.phase == .signedOut)
        #expect(forgets == 1)
    }

    @Test func restartingWhileSignedInKeepsTheStoredProfileEvenOffline() async {
        let backend = FakeBackend(token: "bearer", currentUser: .failure(URLError(.notConnectedToInternet)))
        var forgets = 0
        let model = SessionModel(
            backend: backend, identify: { _ in }, resetAnalytics: {}, forgetProfile: { forgets += 1 }
        )
        await model.restore()
        #expect(model.phase == .unreachable)
        backend.currentUserResult = .success(.user(id: userID, onboardingStep: .done))
        await model.restore()
        #expect(model.phase == .signedIn(onboardingStep: .done))
        #expect(forgets == 0)
    }

    @Test func aDeletionAnswered401ShowsWelcome() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        let model = await signedIn(backend)
        backend.deleteResult = .success(.unauthorized)
        await model.deleteAccount()
        #expect(model.phase == .signedOut)
        #expect(backend.store.token == nil)
    }

    @Test func retryingADeletionClearsTheLastError() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .done)))
        let model = await signedIn(backend)
        backend.deleteResult = .success(.refused)
        await model.deleteAccount()
        #expect(model.deleteAccountError != nil)
        model.clearDeleteAccountError()
        #expect(model.deleteAccountError == nil)
        backend.deleteResult = .success(.deleted)
        await model.deleteAccount()
        #expect(model.deleteAccountError == nil)
        #expect(model.phase == .signedOut)
    }

    @Test func showsTheNextOnboardingStepOnceSignedIn() async {
        let backend = FakeBackend(token: "bearer", currentUser: .success(.user(id: userID, onboardingStep: .profile)))
        let model = SessionModel(backend: backend, identify: { _ in }, resetAnalytics: {})
        await model.restore()
        model.showOnboardingStep(.taste)
        #expect(model.phase == .signedIn(onboardingStep: .taste))
        model.showOnboardingStep(.done)
        #expect(model.phase == .signedIn(onboardingStep: .done))
    }

    @Test func ignoresAnOnboardingStepWhileSignedOut() async {
        let model = SessionModel(backend: FakeBackend(), identify: { _ in }, resetAnalytics: {})
        await model.restore()
        model.showOnboardingStep(.taste)
        #expect(model.phase == .signedOut)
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

struct SharedSessionTests {
    private let account = "https://keychain-test-\(UUID().uuidString).invalid"
    private let service = "shared-session-test-\(UUID().uuidString)"

    private func query(service: String, group: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        query[kSecAttrAccessGroup as String] = group
        return query
    }

    private func saveAsOlderBuild(_ token: String, service: String) {
        var item = query(service: service)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #expect(SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
    }

    private func readAsExtension(service: String) throws -> String? {
        var lookup = query(service: service, group: try #require(SharedKeychainItem.group))
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    @Test func anAppSignedInBeforeTheUpdateStaysSignedInAndTheExtensionSeesIt() throws {
        let store = KeychainTokenStore(origin: try #require(URL(string: account)))
        defer { store.delete() }
        saveAsOlderBuild("before-update", service: KeychainTokenStore.service)
        #expect(store.read() == "before-update")
        #expect(try readAsExtension(service: KeychainTokenStore.service) == nil)

        KeychainTokenStore.shareExistingSessions()

        #expect(store.read() == "before-update")
        #expect(try readAsExtension(service: KeychainTokenStore.service) == "before-update")
        KeychainTokenStore.shareExistingSessions()
        #expect(store.read() == "before-update")
        store.delete()
        #expect(store.read() == nil)
    }

    @Test func aSessionAnOlderBuildSavedLaterReplacesTheSharedOne() throws {
        let item = SharedKeychainItem(service: service, account: account)
        defer { item.delete() }
        try item.save("shared")
        saveAsOlderBuild("newer", service: service)

        SharedKeychainItem.shareExisting(service: service)

        #expect(item.read() == "newer")
        #expect(try readAsExtension(service: service) == "newer")
    }

    @Test func aNewSignInIsSharedAndASignOutEndsItForTheExtension() throws {
        let item = SharedKeychainItem(service: service, account: account)
        defer { item.delete() }
        try item.save("token")
        #expect(try readAsExtension(service: service) == "token")
        item.delete()
        #expect(try readAsExtension(service: service) == nil)
    }
}

#if DEBUG && targetEnvironment(simulator)
struct LaunchTokenStoreTests {
    private func file(_ contents: String) throws -> URL {
        let file = URL.temporaryDirectory.appending(path: "LaunchTokenStoreTests-\(UUID().uuidString)")
        try Data(contents.utf8).write(to: file)
        return file
    }

    @Test(arguments: ["http://localhost:3000", "http://127.0.0.1:3000"])
    func signsInToAnAPIOnThisMacWithoutTheKeychain(origin: String) throws {
        let origin = try #require(URL(string: origin))
        let stored = KeychainTokenStore(origin: origin).read()
        let file = try file("token")
        let store = try #require(LaunchTokenStore(origin: origin, file: file))
        #expect(store.read() == "token")
        #expect(LaunchTokenStore(origin: origin, file: file) == nil)
        store.delete()
        #expect(store.read() == nil)
        store.save("next")
        #expect(store.read() == "next")
        #expect(KeychainTokenStore(origin: origin).read() == stored)
    }

    @Test(arguments: [
        "https://api-production-b876792d.up.railway.app",
        "https://api-tag-pr-12.up.railway.app",
        "http://localhost.example.com",
        "http://localhost@example.com",
    ])
    func deletesTheTokenUnusedForAnyOtherAPI(origin: String) throws {
        let origin = try #require(URL(string: origin))
        let file = try file("token")
        #expect(LaunchTokenStore(origin: origin, file: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path()))
    }

    @Test func needsAToken() throws {
        let origin = try #require(URL(string: "http://localhost:3000"))
        #expect(LaunchTokenStore(origin: origin, file: try file("")) == nil)
    }
}
#endif
