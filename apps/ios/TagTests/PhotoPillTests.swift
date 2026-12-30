import SwiftUI
import Testing
import UIKit
@testable import Tag

@MainActor
struct PhotoPillTests {
    /// The width of a Compact photo on iPhone SE, the narrowest there is.
    private let narrowestPhoto: CGFloat = 118

    @Test func compactShowsNoPrice() {
        #expect(PhotoPill.Content.on(product(available: true), in: .compact) == nil)
    }

    @Test func compactMarksWhatIsNoLongerAvailable() {
        #expect(PhotoPill.Content.on(product(available: false), in: .compact) == .unavailable)
    }

    @Test(arguments: [true, false])
    func otherLayoutsShowThePrice(available: Bool) {
        let priced = product(available: available)
        let unpriced = product(price: nil, available: available)

        #expect(PhotoPill.Content.on(priced, in: .default) == .price("$68.00"))
        #expect(PhotoPill.Content.on(priced, in: .wide) == .price("$68.00"))
        #expect(PhotoPill.Content.on(unpriced, in: .default) == nil)
        #expect(PhotoPill.Content.on(unpriced, in: .wide) == nil)
    }

    @Test(arguments: [PhotoPill.Content.price("$68.00"), .unavailable])
    func growsWithItsText(content: PhotoPill.Content) {
        let regular = size(content, width: 440, textSize: .large)
        let largest = size(content, width: 440, textSize: .accessibility5)

        #expect(largest.height > regular.height + 15)
        #expect(largest.width > regular.width + 60)
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func theMarkStaysInsideTheNarrowestPhoto(textSize: DynamicTypeSize) {
        #expect(size(.unavailable, width: narrowestPhoto, textSize: textSize).width <= narrowestPhoto)
    }

    private func product(price: String? = "$68.00", available: Bool) -> ProductCard {
        ProductCard(id: "a", title: "Linen camp shirt", store: "Field Supply", price: price, image: nil, available: available)
    }

    private func size(_ content: PhotoPill.Content, width: CGFloat, textSize: DynamicTypeSize) -> CGSize {
        UIHostingController(rootView: PhotoPill(content: content).dynamicTypeSize(textSize))
            .sizeThatFits(in: CGSize(width: width, height: 1000))
    }
}
