#if DEBUG
import APIClient
import DesignTokens
import SwiftUI

/// Whether a test server answers, read from its health check.
enum TestServerStatus: Equatable, Sendable {
    case available
    /// The address no longer has a server, as when a PR merges and its environment is deleted.
    case gone
    /// No usable answer: offline, not running, or failing.
    case unreachable

    /// - Parameter healthStatusCode: The HTTP status `GET /v1/health` answered with, or `nil` without an answer.
    init(healthStatusCode: Int?) {
        switch healthStatusCode {
        case 200: self = .available
        case 404: self = .gone
        default: self = .unreachable
        }
    }

    /// Asks a server for its health.
    ///
    /// - Parameter origin: The API origin to check.
    /// - Returns: The status, or `nil` when the check was cancelled.
    static func check(_ origin: URL) async -> TestServerStatus? {
        let request = URLRequest(url: origin.appending(path: "v1/health"), timeoutInterval: 15)
        do {
            let (_, response) = try await TagAPI.session.data(for: request)
            return TestServerStatus(healthStatusCode: (response as? HTTPURLResponse)?.statusCode)
        } catch {
            return TagAPI.isCancellation(error) ? nil : .unreachable
        }
    }
}

extension View {
    /// Away from production, names the environment in a tiny badge floating under the Dynamic Island, and covers the view with a
    /// way back to production when the test server doesn't answer.
    ///
    /// The badge takes no room in the layout. A tap hides it until the app is next launched or the environment changes.
    func testEnvironment() -> some View {
        modifier(TestEnvironmentModifier())
    }
}

private struct TestEnvironmentModifier: ViewModifier {
    private struct CheckKey: Equatable {
        let environment: APIEnvironment
        let isActive: Bool
        let attempt: Int
    }

    private struct Failure: Equatable {
        let environment: APIEnvironment
        let status: TestServerStatus
    }

    @Environment(APIStore.self) private var api
    @Environment(SessionModel.self) private var session
    @Environment(\.scenePhase) private var scenePhase
    @State private var failure: Failure?
    @State private var attempt = 0
    @State private var safeAreaTop: CGFloat = 0
    @State private var badgeDismissed = false

    private var currentFailure: Failure? {
        failure?.environment == api.environment ? failure : nil
    }

    private var shownBadge: String? {
        badgeDismissed ? nil : api.environment.testName
    }

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(currentFailure != nil)
            .overlay {
                if let name = api.environment.testName, let currentFailure {
                    TestServerUnavailableView(name: name, status: currentFailure.status) {
                        attempt += 1
                    } switchToProduction: {
                        api.switchTo(.production)
                    }
                }
            }
            .overlay(alignment: .top) {
                if let name = shownBadge {
                    TestBadge(name: name) { badgeDismissed = true }
                        .offset(y: TestBadge.offset(safeAreaTop: safeAreaTop))
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.safeAreaInsets.top) { safeAreaTop = $0 }
            .background(Theme.colors.ground, ignoresSafeAreaEdges: .all)
            .onChange(of: api.environment) { badgeDismissed = false }
            .task(id: CheckKey(environment: api.environment, isActive: scenePhase == .active, attempt: attempt)) {
                await check()
            }
    }

    private func check() async {
        let environment = api.environment
        guard scenePhase == .active, case .custom(let origin) = environment else { return }
        guard let status = await TestServerStatus.check(origin), !Task.isCancelled else { return }
        let wasFailing = currentFailure != nil
        failure = status == .available ? nil : Failure(environment: environment, status: status)
        if wasFailing, status == .available, session.phase == .unreachable { await session.restore() }
    }
}

/// The environment's name on a tiny capsule that hides when tapped.
struct TestBadge: View {
    private static let height: CGFloat = 16
    private static let touchHeight: CGFloat = 44
    private static let maxWidth: CGFloat = 140

    let name: String
    let dismiss: () -> Void

    /// Where the badge goes from the top of the safe area: in the gap under a Dynamic Island or notch, or just below a plain
    /// status bar, which leaves no gap.
    ///
    /// - Parameter safeAreaTop: The height of the top safe area.
    /// - Returns: The offset of the badge's touch area, which reaches up from the capsule, away from the page's controls.
    static func offset(safeAreaTop: CGFloat) -> CGFloat {
        let hasGap = safeAreaTop > 2 * height
        return (hasGap ? 2 : height) - touchHeight
    }

    var body: some View {
        Button(action: dismiss) {
            Text("TEST · \(name)")
                .font(.custom(Theme.Typography.family, fixedSize: 9).weight(.bold))
                .foregroundStyle(Theme.colors.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 6)
                .frame(height: Self.height)
                .background(Theme.colors.lavender, in: .capsule)
                .frame(maxWidth: Self.maxWidth)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: Self.touchHeight, alignment: .bottom)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Test environment, \(name)")
        .accessibilityHint("Hides this badge")
    }
}

private struct TestServerUnavailableView: View {
    let name: String
    let status: TestServerStatus
    let retry: () -> Void
    let switchToProduction: () -> Void

    private var title: String {
        status == .gone ? "The test server is gone" : "Can't reach the test server"
    }

    private var message: String {
        status == .gone
            ? "Nothing is running at \(name) anymore. A PR's test server is deleted when the PR merges."
            : "There's no answer from \(name). Check your connection and that the server is running."
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: Theme.Spacing.space3) {
                Text(title)
                    .font(Theme.Typography.heading.font)
                    .foregroundStyle(Theme.colors.text)
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(Theme.Typography.body.font)
                    .foregroundStyle(Theme.colors.muted)
                Button("Switch to production", action: switchToProduction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.colors.lavender)
                    .foregroundStyle(Theme.colors.ink)
                Button("Try again", action: retry)
                    .foregroundStyle(Theme.colors.text)
                    .frame(minHeight: 44)
            }
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.space6)
        }
    }
}
#endif
