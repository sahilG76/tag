import UIKit

/// Decodes a [BlurHash](https://blurha.sh) string into a small, blurry image to show while a photo loads.
nonisolated enum BlurHash {
    /// Decodes a blurhash.
    ///
    /// - Parameters:
    ///   - hash: The blurhash, e.g. `LEHV6nWB2yk8pyo0adR*.7kCMdnj`.
    ///   - width: The decoded image's width in pixels. A few dozen is enough: it is scaled up and blurry by design.
    ///   - height: The decoded image's height in pixels.
    ///   - punch: Contrast; 1 is the encoder's own.
    /// - Returns: The image, or `nil` when `hash` is not a valid blurhash.
    static func image(from hash: String, width: Int = 32, height: Int = 32, punch: Float = 1) -> UIImage? {
        guard let pixels = decode(hash, width: width, height: height, punch: punch) else { return nil }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data),
              let cgImage = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              )
        else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// Decodes a blurhash into packed 8-bit RGB pixels, row by row.
    ///
    /// - Parameters:
    ///   - hash: The blurhash.
    ///   - width: Pixels per row.
    ///   - height: Rows.
    ///   - punch: Contrast; 1 is the encoder's own.
    /// - Returns: `width × height × 3` bytes, or `nil` when `hash` is not a valid blurhash.
    static func decode(_ hash: String, width: Int, height: Int, punch: Float = 1) -> [UInt8]? {
        let characters = Array(hash)
        guard characters.count >= 6, width > 0, height > 0, let sizeFlag = decode83(characters[0..<1]) else { return nil }
        let componentsX = sizeFlag % 9 + 1
        let componentsY = sizeFlag / 9 + 1
        guard characters.count == 4 + 2 * componentsX * componentsY,
              let quantisedMaximum = decode83(characters[1..<2]),
              let dcValue = decode83(characters[2..<6])
        else { return nil }

        let maximum = Float(quantisedMaximum + 1) / 166 * punch
        var colors = [decodeDC(dcValue)]
        for index in 1..<(componentsX * componentsY) {
            let start = 4 + index * 2
            guard let value = decode83(characters[start..<(start + 2)]) else { return nil }
            colors.append(decodeAC(value, maximum: maximum))
        }

        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                var rgb: (Float, Float, Float) = (0, 0, 0)
                for j in 0..<componentsY {
                    for i in 0..<componentsX {
                        let basis = cos(Float.pi * Float(x * i) / Float(width)) * cos(Float.pi * Float(y * j) / Float(height))
                        let color = colors[i + j * componentsX]
                        rgb.0 += color.0 * basis
                        rgb.1 += color.1 * basis
                        rgb.2 += color.2 * basis
                    }
                }
                let offset = (x + y * width) * 3
                pixels[offset] = linearToSRGB(rgb.0)
                pixels[offset + 1] = linearToSRGB(rgb.1)
                pixels[offset + 2] = linearToSRGB(rgb.2)
            }
        }
        return pixels
    }

    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~")
    private static let digits: [Character: Int] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })

    private static func decode83(_ characters: ArraySlice<Character>) -> Int? {
        var value = 0
        for character in characters {
            guard let digit = digits[character] else { return nil }
            value = value * 83 + digit
        }
        return value
    }

    private static func decodeDC(_ value: Int) -> (Float, Float, Float) {
        (sRGBToLinear(value >> 16), sRGBToLinear((value >> 8) & 255), sRGBToLinear(value & 255))
    }

    private static func decodeAC(_ value: Int, maximum: Float) -> (Float, Float, Float) {
        func component(_ quantised: Int) -> Float {
            let centred = (Float(quantised) - 9) / 9
            return copysign(centred * centred, centred) * maximum
        }
        return (component(value / (19 * 19)), component((value / 19) % 19), component(value % 19))
    }

    private static func sRGBToLinear(_ value: Int) -> Float {
        let v = Float(value) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private static func linearToSRGB(_ value: Float) -> UInt8 {
        let v = max(0, min(1, value))
        let srgb = v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
        return UInt8(srgb * 255 + 0.5)
    }
}
