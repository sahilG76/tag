import Foundation
import Testing

@testable import Tag

private struct Failed: Error {}

@MainActor
private final class FakeHiddenProducts: HiddenProductsBackend {
    var errors: [any Error] = []
    private(set) var calls: [String] = []

    func hide(productID: String) async throws {
        calls.append("hide \(productID)")
        try fail()
    }

    func unhide(productID: String) async throws {
        calls.append("unhide \(productID)")
        try fail()
    }

    private func fail() throws {
        if !errors.isEmpty { throw errors.removeFirst() }
    }
}

@MainActor
@Suite struct HiddenProductsTests {
    private let backend = FakeHiddenProducts()
    private let tags = TagStore.live(api: APIStore(), accountID: nil)
    private let hidden: HiddenProducts

    init() {
        hidden = HiddenProducts(backend: backend, tags: tags)
    }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() {
            await Task.yield()
        }
        #expect(condition())
    }

    @Test func hidesAtOnceAndUndoBringsItBack() async {
        hidden.hide("a")
        #expect(hidden.ids == ["a"])
        #expect(tags.toast?.message == "We'll suggest less like this")
        #expect(tags.toast?.kind == .success)

        tags.toast?.undo?()
        #expect(hidden.ids.isEmpty)
        await settle { backend.calls == ["hide a", "unhide a"] }
    }

    @Test func onlyTheLatestHideOffersUndo() {
        hidden.hide("a")
        hidden.hide("b")

        #expect(tags.toasts.count == 1)
        tags.toast?.undo?()
        #expect(hidden.ids == ["a"])
    }

    @Test func aFailedHideBringsItBackWithRetry() async {
        backend.errors = [Failed()]
        hidden.hide("a")
        await settle { tags.toast?.kind == .failure }
        #expect(hidden.ids.isEmpty)
        #expect(tags.toasts.count == 1)

        tags.toast?.retry?()
        #expect(hidden.ids == ["a"])
        await settle { backend.calls == ["hide a", "hide a"] }
    }

    @Test func aFailedHideThatWasUndoneSaysNothing() async {
        backend.errors = [Failed()]
        hidden.hide("a")
        tags.toast?.undo?()
        await settle { backend.calls == ["hide a", "unhide a"] }

        #expect(hidden.ids.isEmpty)
        #expect(tags.toasts.allSatisfy { $0.kind == .success })
    }

    @Test func aFailedUndoHidesItAgainWithRetry() async {
        hidden.hide("a")
        await settle { backend.calls == ["hide a"] }
        backend.errors = [Failed()]
        tags.toast?.undo?()
        await settle { tags.toasts.contains { $0.kind == .failure } }
        #expect(hidden.ids == ["a"])

        tags.toast?.retry?()
        #expect(hidden.ids.isEmpty)
    }

    @Test func aProductTaggedElsewhereComesBackWithoutAnError() async {
        backend.errors = [HideError.alreadyTagged]
        hidden.hide("a")
        await settle { hidden.ids.isEmpty }
        #expect(tags.toasts.isEmpty)
    }

    @Test func savingATagShowsTheProductAgain() {
        hidden.hide("a")
        tags.onSaved("a")
        #expect(hidden.ids.isEmpty)
    }
}
