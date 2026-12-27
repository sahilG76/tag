import Foundation
import Testing

@testable import Tag

@Suite struct InviteLinkTests {
    private let base = URL(string: "https://tag.example")

    @Test(arguments: ["https://tag.example/i/Abc1", "tag://i/Abc1", "TAG://I/Abc1", "https://TAG.example/i/Abc1?x=1"])
    func readsTheCode(link: String) throws {
        #expect(InviteLink.code(in: try #require(URL(string: link)), base: base) == "Abc1")
    }

    @Test(arguments: [
        "https://other.example/i/Abc1", "http://tag.example/i/Abc1", "https://tag.example/b/Abc1", "https://tag.example/i",
        "https://tag.example/i/Abc1/more", "tag://i", "tag://friends", "tag://i/a%2Fb", "tag://i/..",
        "com.googleusercontent.apps.123:/oauth2redirect",
    ])
    func ignoresOtherLinks(link: String) throws {
        #expect(InviteLink.code(in: try #require(URL(string: link)), base: base) == nil)
    }

    @Test func webLinksAreNotInvitesWithoutAWebAddress() throws {
        #expect(InviteLink.code(in: try #require(URL(string: "https://tag.example/i/Abc1")), base: nil) == nil)
        #expect(InviteLink.url(code: "Abc1", base: nil) == nil)
    }

    @Test func aSharedLinkReadsBack() throws {
        let link = try #require(InviteLink.url(code: "Abc1", base: base))
        #expect(link.absoluteString == "https://tag.example/i/Abc1")
        #expect(InviteLink.code(in: link, base: base) == "Abc1")
    }
}

@MainActor
@Suite struct ReceivedInviteTests {
    private let suite = "ReceivedInviteTests.\(UUID().uuidString)"

    private func invite() throws -> ReceivedInvite {
        ReceivedInvite(defaults: try #require(UserDefaults(suiteName: suite)), base: nil)
    }

    @Test func survivesARelaunchUntilCleared() throws {
        let first = try invite()
        first.receive(try #require(URL(string: "tag://i/Abc1")))
        #expect(try invite().code == "Abc1")
        first.clear()
        #expect(try invite().code == nil)
    }

    @Test func keepsTheLatestInviteAndIgnoresOtherLinks() throws {
        let received = try invite()
        received.receive(try #require(URL(string: "tag://i/Abc1")))
        received.user = Friend(id: "maya", username: "maya", name: "Maya Chen", photoKey: nil, pronouns: nil)
        received.receive(try #require(URL(string: "tag://explore")))
        #expect(received.code == "Abc1")
        #expect(received.user != nil)
        received.receive(try #require(URL(string: "tag://i/Def2")))
        #expect(received.code == "Def2")
        #expect(received.user == nil)
    }
}
