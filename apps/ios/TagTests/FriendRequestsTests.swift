import APIClient
import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

private func person(_ id: String, _ connection: FriendConnection = .none) -> Person {
    Person(user: Friend(id: id, username: id, name: "\(id.capitalized) Chen", photoKey: nil, pronouns: nil), connection: connection)
}

/// Holds a call open until the test releases it.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func wait() async {
        for await _ in stream { return }
    }

    func open() {
        continuation.finish()
    }
}

/// Waits up to 10 seconds until `condition` holds.
@MainActor
private func eventually(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(condition())
}

/// Answers with what the test sets and records every call.
@MainActor
private final class FakeRequests: FriendRequestsBackend {
    var lists: () async throws -> FriendRequestLists = { FriendRequestLists(incoming: [], outgoing: []) }
    var write: () async throws -> Void = {}
    var friendList: () async throws -> [Friend] = { [] }
    var sendsNew = true
    var inviterAnswer: () async throws -> Inviter = { Inviter(name: "Maya Chen", photoKey: nil) }
    var searches: [String: () async throws -> [Person]] = [:]
    private(set) var calls: [String] = []

    func friendRequests() async throws -> FriendRequestLists {
        calls.append("list")
        return try await lists()
    }

    func sendRequest(toUserID userID: String) async throws -> SentRequest {
        calls.append("send \(userID)")
        try await write()
        return SentRequest(id: "sent-\(userID)", isNew: sendsNew)
    }

    func sendRequest(inviteCode: String) async throws -> (user: Friend, request: SentRequest) {
        calls.append("send by code \(inviteCode)")
        try await write()
        return (person("maya").user, SentRequest(id: "sent-maya", isNew: sendsNew))
    }

    func inviteCode() async throws -> String {
        calls.append("code")
        try await write()
        return "Mine1"
    }

    func inviter(code: String) async throws -> Inviter {
        calls.append("inviter \(code)")
        return try await inviterAnswer()
    }

    func friends() async throws -> [Friend] { try await friendList() }

    func cancelRequest(_ requestID: String) async throws {
        calls.append("cancel \(requestID)")
        try await write()
    }

    func acceptRequest(_ requestID: String) async throws {
        calls.append("accept \(requestID)")
        try await write()
    }

    func declineRequest(_ requestID: String) async throws {
        calls.append("decline \(requestID)")
        try await write()
    }

    func searchPeople(_ username: String) async throws -> [Person] {
        calls.append("search \(username)")
        guard let answer = searches[username] else { throw Failed() }
        return try await answer()
    }
}

@MainActor
@Suite struct FriendRequestsModelTests {
    private let backend = FakeRequests()
    private let maya = person("maya", .incoming(requestID: "r1"))

    private func ids(_ people: [Person]) -> [String] { people.map(\.id) }

    @Test func acceptingTakesTheRequestOutAndSaysSo() async {
        var events: [AnalyticsEvent] = []
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya, person("ben", .incoming(requestID: "r2"))], outgoing: []) }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { events.append($0) }
        await model.load()

        await model.act(on: maya)

        #expect(ids(model.incoming) == ["ben"])
        #expect(model.toast?.message == "You and Maya are friends")
        #expect(model.friendshipCount == 1)
        #expect(events == [.friendRequestAccepted])
        #expect(backend.calls == ["list", "accept r1"])
    }

    @Test func aSecondTapWhileAcceptingDoesNothing() async {
        let gate = Gate()
        backend.write = { await gate.wait() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        let first = Task { await model.act(on: maya) }
        await eventually { model.isBusy(maya) }

        await model.act(on: maya)
        gate.open()
        _ = await first.value

        #expect(model.friendshipCount == 1)
        #expect(backend.calls == ["accept r1"])
    }

    @Test func aFailedAnswerBringsTheRequestBack() async {
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        backend.write = { throw Failed() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.load()

        await model.decline(maya)
        #expect(ids(model.incoming) == ["maya"])
        #expect(model.toast?.message == "Couldn't decline — try again")

        await model.act(on: maya)
        #expect(ids(model.incoming) == ["maya"])
        #expect(model.toast?.message == "Couldn't accept — try again")
        #expect(model.friendshipCount == 0)
    }

    @Test func decliningSaysNothing() async {
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.load()
        await model.decline(maya)
        #expect(model.incoming.isEmpty)
        #expect(model.toast == nil)
    }

    @Test func aRequestThatIsGoneReadsTheSameWhateverHappened() async {
        backend.write = { throw FriendRequestFailure.requestGone }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }

        #expect(await !model.act(on: maya))
        #expect(model.toast?.message == FriendRequestsModel.goneMessage)
        #expect(await !model.act(on: person("ben", .requested(requestID: "r2"))))
        #expect(model.toast?.message == FriendRequestsModel.goneMessage)
        #expect(model.incoming.isEmpty && model.outgoing.isEmpty)
    }

    @Test func aListAskedForBeforeAnAnswerNeverBringsTheRequestBack() async {
        let gate = Gate()
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        await model.load()
        backend.lists = { [maya] in await gate.wait(); return FriendRequestLists(incoming: [maya], outgoing: []) }
        let late = Task { await model.load() }
        await eventually { backend.calls.count == 2 }

        await model.decline(maya)
        gate.open()
        await late.value

        #expect(model.incoming.isEmpty)
    }

    @Test func sendingAndCancellingShowAtOnceInEveryList() async {
        var events: [AnalyticsEvent] = []
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { events.append($0) }
        await model.load()

        await model.act(on: person("ben"))
        #expect(model.outgoing.map(\.connection) == [.requested(requestID: "sent-ben")])
        #expect(events == [.friendRequestSent])

        await model.act(on: model.outgoing[0])
        #expect(model.outgoing.isEmpty)
        #expect(backend.calls == ["list", "send ben", "cancel sent-ben"])
    }

    @Test func someoneWhoAskedFirstCanBeAccepted() async {
        backend.write = { throw FriendRequestFailure.alreadyAsked(requestID: "r9") }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        let ben = person("ben")
        await model.act(on: ben)
        #expect(model.current(ben, asOf: 0).connection == .incoming(requestID: "r9"))
        #expect(model.toast == nil)
    }

    @Test func tooManyRequestsHasItsOwnMessage() async {
        backend.write = { throw FriendRequestFailure.rateLimited }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.act(on: person("ben"))
        #expect(model.toast?.message == FriendRequestsModel.rateLimitedMessage)
        #expect(model.outgoing.isEmpty)
    }

    @Test func retryingAnAcceptWhoseAnswerWasLostEndsAsFriends() async {
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        backend.write = { throw Failed() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.load()
        await model.act(on: maya)

        backend.write = { throw FriendRequestFailure.requestGone }
        backend.friendList = { [maya] in [maya.user] }
        #expect(await model.act(on: maya))

        #expect(model.current(maya, asOf: 0).connection == .friend)
        #expect(model.incoming.isEmpty)
        #expect(model.toast?.message == "You and Maya are friends")
        #expect(model.friendshipCount == 1)
        #expect(model.hasFriends)
    }

    @Test func aGoneRequestThatCantBeCheckedCanBeTriedAgain() async {
        backend.write = { throw FriendRequestFailure.requestGone }
        backend.friendList = { throw Failed() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        #expect(await model.act(on: maya))
        #expect(model.current(maya, asOf: 0) == maya)
        #expect(model.toast?.message == "Couldn't accept — try again")
    }

    @Test func addingSomeoneWhoIsAlreadyAFriendRefreshesTheFeed() async {
        backend.write = { throw FriendRequestFailure.alreadyFriends }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.act(on: person("ben"))
        #expect(model.friendshipCount == 1)
        #expect(model.outgoing.isEmpty)
    }

    @Test func anOlderAnswerNeverShowsWhileAChangeIsBeingSaved() async {
        let gate = Gate()
        let ben = person("ben")
        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        backend.write = { await gate.wait() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        let decline = Task { await model.decline(maya) }
        let send = Task { await model.act(on: ben) }
        await eventually { model.isBusy(maya) && model.isBusy(ben) }

        await model.load()
        #expect(model.incoming.isEmpty)
        #expect(ids(model.outgoing) == ["ben"])
        #expect(model.current(ben, asOf: model.moment).connection == .requested(requestID: ""))

        gate.open()
        await decline.value
        _ = await send.value
        #expect(model.incoming.isEmpty)
        #expect(ids(model.outgoing) == ["ben"])
    }

    @Test func aDoubleTapOnAddNeverCancelsTheRequest() async {
        let model = FriendRequestsModel(backend: backend, tapPause: .milliseconds(300)) { _ in }
        await model.act(on: person("ben"))
        await model.act(on: model.outgoing[0])
        #expect(backend.calls == ["send ben"])
        #expect(ids(model.outgoing) == ["ben"])

        try? await Task.sleep(for: .milliseconds(350))
        await model.act(on: model.outgoing[0])
        #expect(backend.calls == ["send ben", "cancel sent-ben"])
    }

    @Test func aRequestThatWasAlreadyOutIsNotCountedAgain() async {
        var events: [AnalyticsEvent] = []
        backend.sendsNew = false
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { events.append($0) }
        await model.act(on: person("ben"))
        #expect(ids(model.outgoing) == ["ben"])
        #expect(events.isEmpty)
    }

    @Test func remembersFriendsFromAnEarlierVisit() async {
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.checkFriends()
        #expect(!model.hasFriends)
        backend.friendList = { [maya] in [maya.user] }
        await model.checkFriends()
        #expect(model.hasFriends)
        backend.friendList = { throw Failed() }
        await model.checkFriends()
        #expect(model.hasFriends)
        #expect(model.friendshipCount == 0)
    }

    @Test func onlyAFailedFirstLoadReplacesTheScreen() async {
        backend.lists = { throw Failed() }
        let model = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        await model.load()
        #expect(model.phase == .failed)

        backend.lists = { [maya] in FriendRequestLists(incoming: [maya], outgoing: []) }
        await model.load()
        backend.lists = { throw Failed() }
        await model.load(quietly: true)
        #expect(model.phase == .loaded)
        #expect(ids(model.incoming) == ["maya"])
        #expect(model.toast == nil)
    }
}

@MainActor
@Suite struct PeopleSearchModelTests {
    private let backend = FakeRequests()
    private let requests: FriendRequestsModel
    private let search: PeopleSearchModel

    init() {
        requests = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        search = PeopleSearchModel(backend: backend, requests: requests, pause: .zero)
    }

    private func type(_ text: String) async {
        search.text = text
        await search.textChanged()
    }

    @Test func searchesWithoutTheAtSignOrSpaces() async {
        backend.searches["maya"] = { [person("maya")] }
        await type(" @maya ")
        #expect(backend.calls == ["search maya"])
        #expect(search.people.map(\.id) == ["maya"])
        #expect(search.searched == "maya")
    }

    @Test func clearingTheFieldForgetsThePeople() async {
        backend.searches["ma"] = { [person("maya")] }
        await type("ma")
        await type("")
        #expect(search.phase == .start)
        #expect(search.people.isEmpty)
        #expect(backend.calls == ["search ma"])
    }

    @Test func aLateAnswerNeverReplacesANewerOne() async {
        let gate = Gate()
        backend.searches["m"] = { await gate.wait(); return [person("mark")] }
        backend.searches["ma"] = { [person("maya")] }
        search.text = "m"
        let first = Task { await search.search() }
        await eventually { backend.calls.count == 1 }

        await type("ma")
        gate.open()
        await first.value

        #expect(search.people.map(\.id) == ["maya"])
    }

    @Test func anAnswerThatLeftBeforeARequestKeepsTheButtonRight() async {
        let gate = Gate()
        backend.searches["ma"] = { [person("maya")] }
        await type("ma")
        backend.searches["ma"] = { await gate.wait(); return [person("maya")] }
        let late = Task { await search.search() }
        await eventually { backend.calls.count == 2 }

        await requests.act(on: search.people[0])
        gate.open()
        await late.value
        #expect(search.people.map(\.connection) == [.requested(requestID: "sent-maya")])

        backend.searches["ma"] = { [person("maya", .friend)] }
        await search.search()
        #expect(search.people.map(\.connection) == [.friend])
    }

    @Test func someoneWhoIsGoneLeavesTheResults() async {
        backend.searches["ma"] = { [person("maya"), person("mark")] }
        await type("ma")
        backend.write = { throw FriendRequestFailure.personNotFound }

        await requests.act(on: search.people[0])
        #expect(search.people.map(\.id) == ["mark"])
        #expect(requests.toast?.message == FriendRequestsModel.personNotFoundMessage)
        #expect(requests.outgoing.isEmpty)

        await search.search()
        #expect(search.people.map(\.id) == ["maya", "mark"])
    }

    @Test func findingThatSomeoneAcceptedRefreshesTheFeedOnce() async {
        await requests.act(on: person("maya"))
        backend.searches["ma"] = { [person("maya", .friend), person("mark", .friend)] }
        await type("ma")
        await search.search()
        #expect(requests.friendshipCount == 1)
        #expect(requests.outgoing.isEmpty)
    }

    @Test func failuresAndLimitsShowTheirOwnState() async {
        await type("x")
        #expect(search.phase == .failed)
        backend.searches["x"] = { throw FriendRequestFailure.rateLimited }
        await search.search()
        #expect(search.phase == .rateLimited)
        backend.searches["x"] = { [] }
        await search.search()
        #expect(search.phase == .loaded)
        #expect(search.people.isEmpty)
    }
}

@MainActor
@Suite struct InviterModelTests {
    private let backend = FakeRequests()
    private let requests: FriendRequestsModel
    private let invite: ReceivedInvite
    private let model: InviterModel

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: "InviterModelTests.\(UUID().uuidString)"))
        requests = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        invite = ReceivedInvite(defaults: defaults, base: nil)
        invite.receive(try #require(URL(string: "tag://i/Abc1")))
        model = InviterModel(invite: invite, backend: backend, requests: requests)
    }

    @Test func showsNobodyWithoutAnInvite() async {
        invite.clear()
        await model.load()
        #expect(model.inviter == nil)
        #expect(backend.calls.isEmpty)
    }

    @Test func addsTheInviterByCodeThenFollowsTheirRequest() async {
        await model.load()
        #expect(model.inviter?.name == "Maya Chen")
        #expect(model.connection == .none)

        await model.act()
        #expect(model.connection == .requested(requestID: "sent-maya"))
        #expect(requests.outgoing.map(\.id) == ["maya"])

        await model.act()
        #expect(model.connection == .none)
        await model.act()
        #expect(backend.calls == ["inviter Abc1", "send by code Abc1", "cancel sent-maya", "send maya"])
    }

    @Test func comingBackToTheStepStillShowsRequested() async {
        await model.load()
        await model.act()
        backend.lists = { FriendRequestLists(incoming: [], outgoing: [person("maya", .requested(requestID: "sent-maya"))]) }

        let newRequests = FriendRequestsModel(backend: backend, tapPause: .zero) { _ in }
        let again = InviterModel(invite: invite, backend: backend, requests: newRequests)
        await newRequests.load()
        await again.load()

        #expect(again.connection == .requested(requestID: "sent-maya"))
    }

    @Test func anInviterWhoAskedFirstShowsAccept() async {
        await model.load()
        backend.lists = { FriendRequestLists(incoming: [person("maya", .incoming(requestID: "r1"))], outgoing: []) }
        backend.write = { throw FriendRequestFailure.alreadyAsked(requestID: "r1") }
        await model.act()
        #expect(model.connection == .incoming(requestID: "r1"))
        #expect(requests.toast == nil)
    }

    @Test func anInviterWhoIsAFriendSaysSo() async {
        await model.load()
        backend.write = { throw FriendRequestFailure.alreadyFriends }
        await model.act()
        #expect(model.connection == .friend)
        #expect(requests.hasFriends)
    }

    @Test func aFailedRequestKeepsAddAndSaysWhy() async {
        await model.load()
        backend.write = { throw Failed() }
        await model.act()
        #expect(model.connection == .none)
        #expect(!model.isBusy)
        #expect(requests.toast?.message == FriendRequestsModel.sendFailedMessage)
    }

    @Test func aCodeThatDoesNotWorkIsForgotten() async {
        backend.inviterAnswer = { throw FriendRequestFailure.personNotFound }
        await model.load()
        #expect(model.inviter == nil)
        #expect(invite.code == nil)
    }

    @Test func aFailedLookupKeepsTheInviteForLater() async {
        backend.inviterAnswer = { throw Failed() }
        await model.load()
        #expect(model.inviter == nil)
        #expect(invite.code == "Abc1")
    }
}

@MainActor
@Suite struct InviteShareModelTests {
    private let backend = FakeRequests()

    @Test func sharesTheWebLinkAndReadsItOnce() async throws {
        let base = try #require(URL(string: "https://tag.example"))
        let share = InviteShareModel(backend: backend, base: base)
        await share.load()
        await share.load()
        #expect(share.phase == .ready(try #require(URL(string: "https://tag.example/i/Mine1"))))
        #expect(backend.calls == ["code"])
    }

    @Test func isHiddenAndAsksNothingWithoutAWebAddress() async {
        let share = InviteShareModel(backend: backend, base: nil)
        await share.load()
        #expect(!share.isAvailable)
        #expect(backend.calls.isEmpty)
    }

    @Test func aFailureCanBeRetried() async throws {
        let share = InviteShareModel(backend: backend, base: try #require(URL(string: "https://tag.example")))
        backend.write = { throw Failed() }
        await share.load()
        #expect(share.phase == .failed)
        backend.write = {}
        await share.load()
        #expect(share.phase != .failed)
    }
}

@Suite struct FriendRequestTextTests {
    @Test(arguments: [
        (0, false, "Continue without friends"), (0, true, "Continue"), (1, false, "Continue · 1 request sent"),
        (2, true, "Continue · 2 requests sent"),
    ])
    @MainActor func onboardingsButtonCountsRequests(sent: Int, hasFriend: Bool, expected: String) {
        #expect(AddFriendsModel.continueTitle(sent: sent, hasFriend: hasFriend) == expected)
    }

    @Test func aSearchResultDecodesWithItsRequest() throws {
        let json = """
        {"id":"1","username":"maya","name":"Maya Chen","photoKey":null,"connection":"incoming","requestId":"r1"}
        """
        let result = try JSONDecoder().decode(Components.Schemas.UserSearchResult.self, from: Data(json.utf8))
        #expect(Person(result)?.connection == .incoming(requestID: "r1"))
    }
}
