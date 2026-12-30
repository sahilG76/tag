import SwiftUI
import Testing
import UIKit
@testable import Tag

@MainActor
struct ProfileAvatarTextSizeTests {
    @Test func initialKeepsItsSizeAtTheLargestText() throws {
        #expect(try drawing(at: .accessibility5, photoKey: nil) == drawing(at: .large, photoKey: nil))
    }

    @Test func photoKeepsItsSizeAndShapeAtTheLargestText() throws {
        let photoKey = "u/profile-avatar-tests/photo"
        ProfileAvatar.remember(stripes, photoKey: photoKey)

        let largest = try drawing(at: .accessibility5, photoKey: photoKey)

        #expect(try largest == drawing(at: .large, photoKey: photoKey))
        #expect(try largest != drawing(at: .large, photoKey: nil))
    }

    private var stripes: UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240)).image { context in
            for stripe in 0..<6 {
                (stripe.isMultiple(of: 2) ? UIColor.red : .blue).setFill()
                context.fill(CGRect(x: stripe * 40, y: 0, width: 40, height: 240))
            }
        }
    }

    private func drawing(at textSize: DynamicTypeSize, photoKey: String?) throws -> Data {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        window.rootViewController = UIHostingController(
            rootView: ProfileAvatar(name: "Ava", photoKey: photoKey, size: 56).dynamicTypeSize(textSize)
        )
        window.isHidden = false
        window.layoutIfNeeded()
        return try #require(
            UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }.pngData()
        )
    }
}
