import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A page's picture as the agent gets it: a JPEG exactly as wide as asked for, whatever the screen's scale.
struct BrowserSnapshot: Equatable {
    static let quality = 0.7

    let jpeg: Data
    let width: Int
    let height: Int

    /// nil when `image` is empty or can't be drawn or encoded.
    init?(_ image: CGImage, width: Int) {
        guard image.width > 0, image.height > 0 else { return nil }
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        // JPEG has no transparency: a page with none of its own background is white, as WebKit shows it.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        let data = NSMutableData()
        guard let scaled = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: Self.quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        jpeg = data as Data
        self.width = width
        self.height = height
    }
}
