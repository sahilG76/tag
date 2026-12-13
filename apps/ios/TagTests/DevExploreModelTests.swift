import Foundation
import Testing

@testable import Tag

private struct LoadFailed: Error {}

@Suite struct DevExploreModelTests {
    private let card = ProductCard(id: "p1", title: "Canvas Chore Coat", store: "Fieldnote Supply", price: "$188.00", image: nil, available: true)

    @Test func showsLoadedProducts() async {
        let model = DevExploreModel()

        await model.load { [card] }

        #expect(model.phase == .loaded([card]))
    }

    @Test func showsAFailure() async {
        let model = DevExploreModel()

        await model.load { throw LoadFailed() }

        guard case .failed = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }
    }

    @Test(arguments: [CancellationError() as any Error, URLError(.cancelled)])
    func ignoresCancellation(error: any Error) async {
        let model = DevExploreModel()

        await model.load { throw error }

        #expect(model.phase == .loading)
    }

    @Test func ignoresAFailureAfterItsTaskIsCancelled() async {
        let model = DevExploreModel()
        let task = Task {
            await model.load {
                withUnsafeCurrentTask { $0?.cancel() }
                throw LoadFailed()
            }
        }

        await task.value

        #expect(model.phase == .loading)
    }

    @Test func ignoresProductsThatArriveAfterItsTaskIsCancelled() async {
        let model = DevExploreModel()
        let task = Task { [card] in
            await model.load {
                withUnsafeCurrentTask { $0?.cancel() }
                return [card]
            }
        }

        await task.value

        #expect(model.phase == .loading)
    }

    @Test func recoversAfterAFailure() async {
        let model = DevExploreModel()
        await model.load { throw LoadFailed() }

        await model.load { [card] }

        #expect(model.phase == .loaded([card]))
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
