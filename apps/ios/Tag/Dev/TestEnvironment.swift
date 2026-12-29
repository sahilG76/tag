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
    /// Away from production, names the environment in a badge in its own strip at the top of this view, and covers the view with
    /// a way back to production when the test server doesn't answer.
    ///
    /// Dismissing the badge gives its strip to the view until the app is next launched or the environment changes.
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
    @State private var switchingEnvironment = false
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
                    TestBadge(name: name) {
                        switchingEnvironment = true
                    } dismiss: {
                        badgeDismissed = true
                    }
                    .offset(y: -TestBadge.stripHeight)
                }
            }
            .background(TopStrip(height: shownBadge == nil ? 0 : TestBadge.stripHeight).accessibilityHidden(true))
        .background(Theme.colors.ground, ignoresSafeAreaEdges: .all)
        .onChange(of: api.environment) { badgeDismissed = false }
        .sheet(isPresented: $switchingEnvironment) { DevEnvironmentView() }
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

/// Lowers the top safe area of the whole window, so every screen, tab and navigation bar leaves room for a strip there.
private struct TopStrip: UIViewRepresentable {
    let height: CGFloat

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) { probe.height = height }

    final class Probe: UIView {
        var height: CGFloat = 0 {
            didSet { apply() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func apply() {
            window?.rootViewController?.additionalSafeAreaInsets.top = height
        }
    }
}

private struct TestBadge: View {
    static let stripHeight: CGFloat = 24
    private static let capsuleHeight: CGFloat = 20
    private static let dismissWidth: CGFloat = 24
    private static let dismissReachAbove: CGFloat = 8
    private static let dismissReachBeside: CGFloat = 36

    let name: String
    let switchEnvironment: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: switchEnvironment) {
                Text("TEST · \(name)")
                    .font(.custom(Theme.Typography.family, fixedSize: 12).weight(.bold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 10)
                    .frame(height: Self.stripHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Test environment, \(name)")
            .accessibilityHint("Changes the API environment")
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: Self.dismissWidth, height: Self.stripHeight)
                    .padding(.trailing, Self.dismissReachBeside)
                    .padding(.top, Self.dismissReachAbove)
                    .contentShape(Rectangle())
            }
            .padding(.top, -Self.dismissReachAbove)
            .accessibilityLabel("Hide test badge")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.colors.ink)
        .background {
            Capsule()
                .fill(Theme.colors.lavender)
                .frame(height: Self.capsuleHeight)
                .padding(.trailing, Self.dismissReachBeside)
        }
        .padding(.leading, Self.dismissReachBeside)
        .padding(.horizontal, Theme.Spacing.space4)
        .frame(maxWidth: .infinity)
        .frame(height: Self.stripHeight)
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
