import APIClient
import Foundation
import Testing

@testable import Tag

@Suite struct ProductCardTests {
    @Test func formatsPricesInMinorUnits() {
        let price = ProductCard.formatPrice(cents: 18800, currency: "USD", locale: Locale(identifier: "en_US"))
        #expect(price == "$188.00")
    }

    @Test func buildsImageURLsForEachCDNWidth() throws {
        let image = ProductImage(key: "p/abc123", width: 1080, height: 1350, blurhash: nil)
        let base = try #require(URL(string: "https://img.example.com"))

        #expect(image.url(.compact, base: base)?.absoluteString == "https://img.example.com/p/abc123/360.webp")
        #expect(image.url(.default, base: base)?.absoluteString == "https://img.example.com/p/abc123/540.webp")
        #expect(image.url(.wide, base: base)?.absoluteString == "https://img.example.com/p/abc123/1080.webp")
        #expect(image.url(.detail, base: base)?.absoluteString == "https://img.example.com/p/abc123/1440.webp")
        #expect(image.aspectRatio == 0.8)
    }

    @Test func hasNoImageURLWithoutACDN() {
        let image = ProductImage(key: "p/abc123", width: 1080, height: 1350, blurhash: nil)
        #expect(image.url(.default, base: nil) == nil)
    }
}

@Suite struct GridLayoutTests {
    @Test func columnsAndDetailsPerLayout() {
        #expect(GridLayout.compact.columns == 3)
        #expect(GridLayout.default.columns == 2)
        #expect(GridLayout.wide.columns == 1)
        #expect(!GridLayout.compact.showsDetails)
        #expect(GridLayout.default.showsDetails)
        #expect(GridLayout.wide.showsDetails)
    }

    @Test func requestsTheCDNWidthForEachLayout() {
        #expect(GridLayout.compact.cdnWidth == .compact)
        #expect(GridLayout.default.cdnWidth == .default)
        #expect(GridLayout.wide.cdnWidth == .wide)
    }

    @Test func sizesTheTagButtonPerLayout() {
        #expect(GridLayout.compact.tagButtonSize.rawValue == 24)
        #expect(GridLayout.default.tagButtonSize.rawValue == 34)
        #expect(GridLayout.wide.tagButtonSize.rawValue == 34)
        #expect(TagButton.Size.feed.rawValue == 28)
    }
}

@Suite struct MasonryColumnsTests {
    @Test func putsEachItemInTheShortestColumn() {
        let columns = MasonryColumns.distribute(heights: [300, 100, 100, 100, 50], columns: 2)

        #expect(columns == [[0, 4], [1, 2, 3]])
    }

    @Test func breaksTiesTowardTheLeftmostColumn() {
        let columns = MasonryColumns.distribute(heights: [100, 100, 100, 100], columns: 3)

        #expect(columns == [[0, 3], [1], [2]])
    }

    @Test func keepsOrderInOneColumn() {
        #expect(MasonryColumns.distribute(heights: [5, 1, 3], columns: 1) == [[0, 1, 2]])
    }

    @Test func waitsForTheGridWidth() {
        #expect(MasonryColumns.distribute(aspectRatios: [1, 0.5, 2], width: 0, layout: .default).isEmpty)
    }

    @Test func balancesColumnsByAspectRatioOnceTheWidthIsKnown() {
        let columns = MasonryColumns.distribute(aspectRatios: [0.5, 1, 1, 2], width: 370, layout: .default)

        #expect(columns == [[0, 3], [1, 2]])
    }

    @Test func treatsZeroColumnsAsOne() {
        #expect(MasonryColumns.distribute(heights: [5, 1], columns: 0) == [[0, 1]])
    }
}

@Suite struct BlurHashTests {
    @Test func decodesAValidHash() throws {
        let pixels = try #require(BlurHash.decode("LEHV6nWB2yk8pyo0adR*.7kCMdnj", width: 4, height: 3))

        #expect(pixels.count == 4 * 3 * 3)
        #expect(pixels.contains { $0 != 0 })
    }

    @Test func decodesASolidColor() throws {
        let pixels = try #require(BlurHash.decode("00TI:j", width: 2, height: 2))

        #expect(Set(stride(from: 0, to: pixels.count, by: 3).map { pixels[$0] }).count == 1)
    }

    @Test(arguments: ["", "short", "LEHV6nWB2yk8pyo0adR*.7kCMdn", "LEHV6nWB2yk8pyo0adR*.7kCMdn\u{e9}"])
    func rejectsAnInvalidHash(hash: String) {
        #expect(BlurHash.decode(hash, width: 4, height: 4) == nil)
    }
}

@Suite struct ProductDetailTests {
    private func detail(
        department: [String] = ["men", "women"],
        extras: [Components.Schemas.ProductExtraImage] = [],
        image: Components.Schemas.ProductImage? = .init(blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj", height: 1350, key: "p/main", width: 1080),
        hasStoreLink: Bool = true
    ) -> Components.Schemas.ProductDetail {
        .init(
            value1: .init(
                available: true, brand: "Fieldnote", currency: "USD", id: "01900000-0000-7000-8000-00000000e001",
                image: image, priceCents: 4200, store: "Fieldnote Supply", tagged: false, title: "Canvas tote"
            ),
            value2: .init(
                department: department, extraImages: extras, fitNote: "One size", hasStoreLink: hasStoreLink, outPath: "/v1/out/01900000-0000-7000-8000-00000000e001",
                styleLabel: nil
            )
        )
    }

    @Test func namesDepartments() {
        #expect(ProductDetail.departmentName("men") == "Men's")
        #expect(ProductDetail.departmentName("women") == "Women's")
        #expect(ProductDetail.departmentName("unisex") == "Unisex")
        #expect(ProductDetail.departmentName("kids") == "Kids")
    }

    @Test func mapsTheAPIProduct() {
        let product = ProductDetail(detail(extras: [.init(height: 1200, key: "p/extra", width: 1000)]))

        #expect(product.card.title == "Canvas tote")
        #expect(product.departments == ["Men's", "Women's"])
        #expect(product.fitNote == "One size")
        #expect(product.styleLabel == nil)
        #expect(product.photos.map(\.key) == ["p/main", "p/extra"])
    }

    @Test func showsARepeatedPhotoOnce() {
        let product = ProductDetail(detail(extras: [
            .init(height: 1350, key: "p/main", width: 1080),
            .init(height: 1200, key: "p/extra", width: 1000),
            .init(height: 1200, key: "p/extra", width: 1000),
        ]))

        #expect(product.photos.map(\.key) == ["p/main", "p/extra"])
    }

    @Test func hasNoPhotosBeforeImagesAreCopied() {
        #expect(ProductDetail(detail(image: nil)).photos.isEmpty)
    }

    @Test(arguments: [true, false]) func knowsWhetherTheStoreMayBeLinked(hasStoreLink: Bool) {
        #expect(ProductDetail(detail(hasStoreLink: hasStoreLink)).hasStoreLink == hasStoreLink)
    }

    @Test func resolvesTheOutLinkAgainstTheAPI() throws {
        let base = try #require(URL(string: "https://api-tag-pr-9.up.railway.app"))

        let url = ProductDetail(detail()).outURL(apiBase: base)

        #expect(url?.absoluteString == "https://api-tag-pr-9.up.railway.app/v1/out/01900000-0000-7000-8000-00000000e001")
    }
}

@Suite struct FlowLayoutTests {
    @Test func wrapsWhenARowIsFull() {
        let sizes = [CGSize(width: 60, height: 28), CGSize(width: 60, height: 28), CGSize(width: 60, height: 20)]

        let rows = FlowLayout.rows(sizes: sizes, width: 140, spacing: 8)

        #expect(rows.map(\.indices) == [[0, 1], [2]])
        #expect(rows.map(\.width) == [128, 60])
        #expect(rows.map(\.height) == [28, 20])
    }

    @Test func givesAFullWidthViewItsOwnRow() {
        let sizes = [CGSize(width: 40, height: 28), CGSize(width: 140, height: 28), CGSize(width: 40, height: 28)]

        let rows = FlowLayout.rows(sizes: sizes, width: 140, spacing: 8)

        #expect(rows.map(\.indices) == [[0], [1], [2]])
    }
}

private struct LoadFailed: Error {}

@Suite struct TagDetailModelTests {
    private let product = ProductDetail(
        card: ProductCard(id: "a", title: "Canvas tote", store: "Fieldnote Supply", price: "$42.00", image: nil, available: true),
        departments: ["Unisex"], fitNote: nil, styleLabel: nil, photos: [], outPath: "/v1/out/a", hasStoreLink: true
    )

    @Test func showsTheLoadedProduct() async {
        let model = TagDetailModel()

        await model.load { product }

        #expect(model.phase == .loaded(product))
    }

    @Test func showsAFailureThenRetries() async {
        let model = TagDetailModel()
        await model.load { throw LoadFailed() }
        guard case .failed = model.phase else {
            Issue.record("expected failed, got \(model.phase)")
            return
        }

        await model.load {
            #expect(model.phase == .loading)
            return product
        }

        #expect(model.phase == .loaded(product))
    }

    @Test func ignoresCancellation() async {
        let model = TagDetailModel()

        await model.load { throw CancellationError() }

        #expect(model.phase == .loading)
    }

    @Test func keepsTheLoadedProductWhenARefreshFails() async {
        let model = TagDetailModel()
        await model.load { product }

        await model.load { throw LoadFailed() }

        #expect(model.phase == .loaded(product))
    }
}
