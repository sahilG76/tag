import Foundation
import Testing

@testable import Tag

private struct LoadFailed: Error {}

private let production = APIEnvironment.production
private let prEnvironment = APIEnvironment.custom(URL(string: "https://api-tag-pr-9.up.railway.app")!)

private func card(_ id: String) -> ProductCard {
    ProductCard(id: id, title: "Product \(id)", store: "Fieldnote Supply", price: "$188.00", image: nil, available: true)
}

/// Holds a fetch open until the test releases it.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func wait() async {
        for await _ in stream { return }
    }

    func open() {
        continuation.yield()
        continuation.finish()
    }
}

@Suite struct DevExploreModelTests {
    @Test func showsLoadedProducts() async {
        let model = DevExploreModel()

        await model.load(from: production) { [card("a")] }

        #expect(model.phase == .loaded([card("a")]))
    }

    @Test func showsAFailure() async {
        let model = DevExploreModel()

        await model.load(from: production) { throw LoadFailed() }

        guard case .failed = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
    }

    @Test func retriesAfterAFailure() async {
        let model = DevExploreModel()
        await model.load(from: production) { throw LoadFailed() }

        await model.load(from: production) { [card("a")] }

        #expect(model.phase == .loaded([card("a")]))
    }

    @Test func retriesAnEmptyList() async {
        let model = DevExploreModel()
        await model.load(from: production) { [] }

        await model.load(from: production) { [card("a")] }

        #expect(model.phase == .loaded([card("a")]))
    }

    @Test func keepsProductsVisibleWhileRefreshingTheSameEnvironment() async {
        let model = DevExploreModel()
        await model.load(from: production) { [card("a")] }

        await model.load(from: production) {
            #expect(model.phase == .loaded([card("a")]))
            return [card("b")]
        }

        #expect(model.phase == .loaded([card("b")]))
    }

    @Test func showsLoadingAsSoonAsTheEnvironmentChanges() async {
        let model = DevExploreModel()
        await model.load(from: production) { [card("a")] }

        await model.load(from: prEnvironment) {
            #expect(model.phase == .loading)
            return [card("b")]
        }

        #expect(model.phase == .loaded([card("b")]))
    }

    @Test func dropsProductsFromAnEnvironmentThatIsNoLongerCurrent() async {
        let model = DevExploreModel()
        let gate = Gate()
        let staleRefresh = Task {
            await model.load(from: production) {
                await gate.wait()
                return [card("old")]
            }
        }
        while model.environment != production { await Task.yield() }

        await model.load(from: prEnvironment) { [card("new")] }
        gate.open()
        await staleRefresh.value

        #expect(model.phase == .loaded([card("new")]))
    }

    @Test func dropsAFailureFromAnEnvironmentThatIsNoLongerCurrent() async {
        let model = DevExploreModel()
        let gate = Gate()
        let staleRefresh = Task {
            await model.load(from: production) {
                await gate.wait()
                throw LoadFailed()
            }
        }
        while model.environment != production { await Task.yield() }

        await model.load(from: prEnvironment) { [card("new")] }
        gate.open()
        await staleRefresh.value

        #expect(model.phase == .loaded([card("new")]))
    }

    @Test(arguments: [CancellationError() as any Error, URLError(.cancelled)])
    func ignoresCancellation(error: any Error) async {
        let model = DevExploreModel()

        await model.load(from: production) { throw error }

        #expect(model.phase == .loading)
    }

    @Test func ignoresAFailureAfterItsTaskIsCancelled() async {
        let model = DevExploreModel()
        let task = Task {
            await model.load(from: production) {
                withUnsafeCurrentTask { $0?.cancel() }
                throw LoadFailed()
            }
        }

        await task.value

        #expect(model.phase == .loading)
    }

    @Test func ignoresProductsThatArriveAfterItsTaskIsCancelled() async {
        let model = DevExploreModel()
        let task = Task {
            await model.load(from: production) {
                withUnsafeCurrentTask { $0?.cancel() }
                return [card("a")]
            }
        }

        await task.value

        #expect(model.phase == .loading)
    }
}

@Suite struct ProductCardTests {
    @Test func formatsPricesInMinorUnits() {
        let price = ProductCard.formatPrice(cents: 18800, currency: "USD", locale: Locale(identifier: "en_US"))
        #expect(price == "$188.00")
    }

    @Test func buildsImageURLsFromTheCDNBase() throws {
        let image = ProductImage(key: "products/abc/540.webp", width: 1080, height: 1350, blurhash: nil)
        let base = try #require(URL(string: "https://img.example.com"))

        #expect(image.url(base: base)?.absoluteString == "https://img.example.com/products/abc/540.webp")
        #expect(image.url(base: nil) == nil)
        #expect(image.aspectRatio == 0.8)
    }
}
