import DesignTokens
import SafariServices
import SwiftUI

/// The in-app browser, for store pages.
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = UIColor(Theme.colors.text)
        controller.preferredBarTintColor = UIColor(Theme.colors.ground)
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
