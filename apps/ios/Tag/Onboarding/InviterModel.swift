import Foundation
import Observation

/// Whoever invited the viewer, first on onboarding's Add friends, and their button.
///
/// The public lookup gives a name and photo only, so the first request goes by code. Its answer says who they are, and
/// from then on their button follows ``FriendRequestsModel`` like anyone else's.
@MainActor
@Observable
final class InviterModel {
    /// The inviter, once looked up.
    private(set) var inviter: Inviter?

    private var isAsking = false
    private var isFriend = false

    @ObservationIgnored private let invite: ReceivedInvite
    @ObservationIgnored private let backend: any FriendRequestsBackend
    @ObservationIgnored private let requests: FriendRequestsModel

    /// - Parameters:
    ///   - invite: The invite the app was opened with.
    ///   - backend: The invite API.
    ///   - requests: The viewer's requests.
    init(invite: ReceivedInvite, backend: any FriendRequestsBackend, requests: FriendRequestsModel) {
        self.invite = invite
        self.backend = backend
        self.requests = requests
    }

    /// The invite's code, which changes when another invite is opened.
    var code: String? { invite.code }

    /// How the viewer stands to them. Before the first request that isn't known, and shows as Add.
    var connection: FriendConnection {
        if isFriend { return .friend }
        return person?.connection ?? .none
    }

    /// Whether a change for them is still being saved.
    var isBusy: Bool { isAsking || person.map(requests.isBusy) ?? false }

    /// Looks up who the invite is from. A code that doesn't work is forgotten; any other failure shows nobody.
    func load() async {
        inviter = nil
        isFriend = false
        guard let code = invite.code else { return }
        do {
            let found = try await backend.inviter(code: code)
            if code == invite.code { inviter = found }
        } catch FriendRequestFailure.personNotFound {
            if code == invite.code { invite.clear() }
        } catch {}
    }

    /// Does what the button says: Add, Requested (cancel) or Accept.
    func act() async {
        if let person {
            await requests.act(on: person)
            return
        }
        guard let code = invite.code, !isAsking, !isFriend else { return }
        isAsking = true
        defer { isAsking = false }
        let answer = await requests.ask(inviteCode: code)
        guard code == invite.code else { return }
        switch answer {
        case .open(let user): invite.user = user
        case .alreadyFriends: isFriend = true
        case .notFound:
            inviter = nil
            invite.clear()
        case .failed: break
        }
    }

    private var person: Person? {
        guard let user = invite.user else { return nil }
        return (requests.incoming + requests.outgoing).first { $0.id == user.id }
            ?? requests.current(Person(user: user, connection: .none), asOf: 0)
    }
}
