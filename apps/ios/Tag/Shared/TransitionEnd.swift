import SwiftUI
import UIKit

extension View {
    /// Runs an action each time this screen has finished sliding in, unlike `onAppear`, which runs as it starts to.
    ///
    /// Bringing up the keyboard holds up the main thread, so doing it here keeps the slide smooth.
    /// - Parameter action: What to do once the screen is in place.
    func onTransitionEnd(perform action: @escaping () -> Void) -> some View {
        background(TransitionEndObserver(action: action).accessibilityHidden(true))
    }
}

private struct TransitionEndObserver: UIViewControllerRepresentable {
    let action: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.action = action }

    final class Controller: UIViewController {
        var action: () -> Void = {}

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            action()
        }
    }
}
