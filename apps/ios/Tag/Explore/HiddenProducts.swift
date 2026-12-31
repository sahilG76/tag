import APIClient
import Foundation
import Observation

/// Why hiding a product failed.
enum HideError: Error, Equatable {
    case unexpectedResponse
    /// The viewer has tagged the product, so Explore doesn't suggest it.
    case alreadyTagged
}

/// The calls behind "Suggest less like this".
@MainActor
protocol HiddenProductsBackend {
    /// Hides a product from the viewer's Explore and lowers their taste for what it is like.
    ///
    /// - Parameter productID: The product.
    /// - Throws: ``HideError/alreadyTagged`` when the viewer has a Tag of it.
    func hide(productID: String) async throws

    /// Undoes ``hide(productID:)``, giving back the taste it took.
    ///
    /// - Parameter productID: The product.
    func unhide(productID: String) async throws
}

/// The live ``HiddenProductsBackend`` on the current ``APIStore`` environment.
struct APIHiddenProductsBackend: HiddenProductsBackend {
    let api: APIStore

    func hide(productID: String) async throws {
        switch try await api.client.hideProduct(path: .init(productId: productID)) {
        case .noContent: return
        case .conflict: throw HideError.alreadyTagged
        default: throw HideError.unexpectedResponse
        }
    }

    func unhide(productID: String) async throws {
        guard case .noContent = try await api.client.unhideProduct(path: .init(productId: productID)) else {
            throw HideError.unexpectedResponse
        }
    }
}

/// The products the viewer hid from Explore in this session with "Suggest less like this".
///
/// Hiding is optimistic: the product leaves Explore at once, with a toast to undo it, and comes back if the call fails.
/// A product's calls run one after another. Saving a Tag of a hidden product shows it again, as the API does.
@MainActor
@Observable
final class HiddenProducts {
    /// The toast after hiding a product.
    static let hiddenMessage = "We'll suggest less like this"

    private(set) var ids: Set<String> = []

    @ObservationIgnored private let backend: any HiddenProductsBackend
    @ObservationIgnored private let tags: TagStore
    @ObservationIgnored private var calls: [String: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - backend: Makes the calls.
    ///   - tags: The app-wide store that shows toasts and reports saved Tags.
    init(backend: any HiddenProductsBackend, tags: TagStore) {
        self.backend = backend
        self.tags = tags
        tags.onSaved = { [weak self] in self?.ids.remove($0) }
    }

    /// Hides a product from Explore and shows a toast with Undo.
    ///
    /// - Parameter productID: The product.
    func hide(_ productID: String) {
        ids.insert(productID)
        let toast = TagStore.Toast.undoable(Self.hiddenMessage) { [weak self] in self?.undo(productID) }
        tags.post(toast)
        enqueue(productID) { [weak self, backend] in
            do {
                try await backend.hide(productID: productID)
            } catch {
                guard let self, ids.remove(productID) != nil else { return }
                tags.dismissToast(toast)
                guard error as? HideError != .alreadyTagged else { return }
                fail { [weak self] in self?.hide(productID) }
            }
        }
    }

    private func undo(_ productID: String) {
        ids.remove(productID)
        enqueue(productID) { [weak self, backend] in
            do {
                try await backend.unhide(productID: productID)
            } catch {
                guard let self, ids.insert(productID).inserted else { return }
                fail { [weak self] in self?.undo(productID) }
            }
        }
    }

    private func enqueue(_ productID: String, call: @escaping @MainActor () async -> Void) {
        let previous = calls[productID]
        calls[productID] = Task {
            await previous?.value
            await call()
        }
    }

    private func fail(retry: @escaping () -> Void) {
        tags.post(TagStore.Toast(message: TagStore.failureMessage, kind: .failure, retry: retry))
    }
}
