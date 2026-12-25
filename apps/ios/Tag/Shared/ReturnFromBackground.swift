import SwiftUI

extension View {
    /// Runs an action when the app comes back from the background, but not after a brief interruption such as
    /// Notification Center or a call banner.
    func onReturnFromBackground(perform action: @escaping () -> Void) -> some View {
        modifier(ReturnFromBackground(action: action))
    }
}

private struct ReturnFromBackground: ViewModifier {
    let action: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase) { _, phase in
            if phase == .background {
                wasInBackground = true
            } else if phase == .active, wasInBackground {
                wasInBackground = false
                action()
            }
        }
    }
}
