import DesignTokens
import Observation
import SwiftUI

/// The viewer's invite link, read once and kept while the screen lives.
@MainActor
@Observable
final class InviteShareModel {
    /// Where the link is in loading.
    enum Phase: Equatable {
        case idle
        case loading
        case ready(URL)
        case failed
    }

    private(set) var phase: Phase = .idle

    @ObservationIgnored private let backend: any FriendRequestsBackend
    @ObservationIgnored private let base: URL?

    /// - Parameters:
    ///   - backend: The invite API.
    ///   - base: The web app's origin. Without one there is nothing to share.
    init(backend: any FriendRequestsBackend, base: URL? = BoardLink.webBaseURL) {
        self.backend = backend
        self.base = base
    }

    /// Whether the build has a web origin to link to.
    var isAvailable: Bool { base != nil }

    /// Reads the link unless it is there or on its way.
    func load() async {
        guard isAvailable, phase == .idle || phase == .failed else { return }
        phase = .loading
        do {
            let code = try await backend.inviteCode()
            phase = InviteLink.url(code: code, base: base).map(Phase.ready) ?? .failed
        } catch {
            phase = Task.isCancelled ? .idle : .failed
        }
    }
}

/// "Share invite link", through the system share sheet. Shows nothing while the build has no web origin.
struct InviteShareButton: View {
    let share: InviteShareModel
    /// Whether it is the main action where it stands.
    var isProminent = false

    var body: some View {
        if share.isAvailable {
            Group {
                switch share.phase {
                case .ready(let link):
                    ShareLink(item: link) { label("Share invite link") }
                case .failed:
                    Button { Task { await share.load() } } label: { label("Couldn't get your link. Retry") }
                case .idle, .loading:
                    label("Share invite link").opacity(0.5)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .buttonStyle(.plain)
            .task { await share.load() }
        }
    }

    private func label(_ title: String) -> some View {
        Text(title)
            .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
            .foregroundStyle(isProminent ? Theme.colors.ink : Theme.colors.text)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(isProminent ? Theme.colors.lavender : .clear, in: .capsule)
            .overlay { if !isProminent { Capsule().strokeBorder(Theme.colors.text, lineWidth: 1.5) } }
            .contentShape(.capsule)
    }
}
