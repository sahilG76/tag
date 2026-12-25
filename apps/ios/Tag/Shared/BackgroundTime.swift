import UIKit

/// Extra time from iOS to finish a short piece of work after the app leaves the screen.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    /// Runs `work`, asking iOS to keep the app running until it is done or the extra time is up.
    ///
    /// - Parameters:
    ///   - name: The work's name in the debugger.
    ///   - work: What to finish.
    static func run(_ name: String, _ work: @escaping @MainActor () async -> Void) {
        let time = BackgroundTime()
        time.id = UIApplication.shared.beginBackgroundTask(withName: name) { time.end() }
        Task {
            await work()
            time.end()
        }
    }

    private func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
