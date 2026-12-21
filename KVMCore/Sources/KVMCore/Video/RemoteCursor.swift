import CoreGraphics
import Foundation

/// The remote pointer's shape, for a viewer to draw as its own cursor. Sized in points.
public struct RemoteCursor: Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let hotspotX: Int
    public let hotspotY: Int
    /// Straight (not premultiplied) RGBA, row after row.
    public let rgba: Data

    /// Apple's 0x450 pixmap once inflated: `w·h` BGRX pixels, then a separate `w·h`
    /// alpha plane. The fourth byte of each pixel is not its alpha.
    init?(appleWidth width: Int, height: Int, hotspotX: Int, hotspotY: Int, inflated: Data) {
        let pixels = width * height
        guard pixels > 0, inflated.count == pixels * 5 else { return nil }
        var rgba = Data(count: pixels * 4)
        let bytes = [UInt8](inflated)
        for i in 0..<pixels {
            rgba[i * 4] = bytes[i * 4 + 2]
            rgba[i * 4 + 1] = bytes[i * 4 + 1]
            rgba[i * 4 + 2] = bytes[i * 4]
            rgba[i * 4 + 3] = bytes[pixels * 4 + i]
        }
        self.width = width
        self.height = height
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.rgba = rgba
    }

    public var cgImage: CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// Apple sends each cursor shape once with its pixels (a store) and then re-selects it
/// by id with an empty body, so the shapes are kept by id.
struct RFBAppleCursorCache {
    private var shapes: [UInt32: RemoteCursor] = [:]

    /// One 0x450 rectangle: the rectangle's x/y are the hotspot and its size the shape's.
    /// Returns the shape to show, or nil to leave the pointer as it is.
    mutating func accept(id: UInt32, width: Int, height: Int, hotspotX: Int, hotspotY: Int, deflated: Data) -> RemoteCursor? {
        guard !deflated.isEmpty else { return shapes[id] }
        guard width > 0, height > 0, width <= 256, height <= 256 else { return nil }
        // Each store is its own zlib stream.
        guard let inflater = try? RFBZlibInflater(),
              let inflated = try? inflater.inflate(deflated, expectedByteCount: width * height * 5),
              let cursor = RemoteCursor(appleWidth: width, height: height, hotspotX: hotspotX, hotspotY: hotspotY, inflated: inflated)
        else { return nil }
        shapes[id] = cursor
        return cursor
    }
}
