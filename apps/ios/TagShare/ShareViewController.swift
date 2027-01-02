import SwiftUI
import UniformTypeIdentifiers

/// The share menu's entry point: shows ``SharePanel`` for the link that was shared.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        let isSignedIn = KeychainTokenStore(origin: APIEnvironment.sharedByApp().baseURL).read() != nil
        let panel = UIHostingController(rootView: SharePanel(
            isSignedIn: isSignedIn,
            loadLink: { [weak self] in await self?.sharedLink() },
            close: { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) }
        ))
        addChild(panel)
        panel.view.frame = view.bounds
        panel.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(panel.view)
        panel.didMove(toParent: self)
    }

    private func sharedLink() async -> SharedLink? {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let provider = items.lazy
            .flatMap { $0.attachments ?? [] }
            .first { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }
        guard let provider else { return nil }
        let url = await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
        return url.flatMap(SharedLink.init)
    }
}
