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
    /// Away from production, names the environment in a badge above this view, and covers the view with a way back to
    /// production when the test server doesn't answer.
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

    private var currentFailure: Failure? {
        failure?.environment == api.environment ? failure : nil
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
            .safeAreaInset(edge: .top, spacing: 0) {
                if let name = api.environment.testName {
                    TestBadge(name: name) { switchingEnvironment = true }
                }
            }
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

private struct TestBadge: View {
    let name: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("TEST · \(name)")
                .font(.custom(Theme.Typography.family, fixedSize: 12).weight(.bold))
                .foregroundStyle(Theme.colors.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .frame(height: 20)
                .background(Theme.colors.lavender, in: Capsule())
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Spacing.space4)
        .frame(maxWidth: .infinity)
        .accessibilityLabel("Test environment, \(name)")
        .accessibilityHint("Changes the API environment")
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
