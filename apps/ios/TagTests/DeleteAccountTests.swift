import Testing

@testable import Tag

struct DeleteAccountUsernameTests {
    private func profile(username: String?) -> AccountProfile {
        AccountProfile(name: "Ben Kim", username: username, pronouns: nil, photoKey: nil)
    }

    @Test(arguments: ["ben.k", "Ben.K", "BEN.K", "@ben.k", "@Ben.K", "  ben.k ", " @ben.k\n"])
    func matchesWhateverTheCaseSpacesAroundItOrLeadingAt(_ typed: String) {
        #expect(profile(username: "ben.k").hasUsername(typed))
    }

    @Test(arguments: ["", " ", "@", "ben", "ben.k2", "benk", "ben .k", "@@ben.k", "ben.k@", "Ben Kim"])
    func anythingElseDoesNotMatch(_ typed: String) {
        #expect(!profile(username: "ben.k").hasUsername(typed))
    }

    @Test(arguments: ["", "@", "ben.k"])
    func nothingMatchesBeforeTheProfileIsMade(_ typed: String) {
        #expect(!profile(username: nil).hasUsername(typed))
    }
}
