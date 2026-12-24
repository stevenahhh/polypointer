import CoreGraphics
import Foundation
import ImageIO
import SeatCore

/// A picture of one whole window: its frame without the shadow, from the top left.
///
/// A window with more than `maxSide` pixels on a side is not cropped. It arrives whole at a lower
/// `scale`, so details are coarser but points convert the same way.
///
/// Points can be off when the window changed its size and back while the picture was taken; see
/// `WindowCapture.capture`.
public struct CapturedImage: Sendable {
    /// Also bounds the memory: at most `maxSide * maxSide` pixels of 4 bytes before compression.
    public static let maxSide = 2560

    public let data: Data
    public let mimeType = "image/png"
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Image pixels per window point, in both directions. Below 1 when a large window was reduced.
    public let scale: Double

    init(data: Data, geometry: CaptureGeometry) {
        self.data = data
        pixelWidth = geometry.width
        pixelHeight = geometry.height
        scale = geometry.scale
    }

    /// The window point shown at a position in the image, in pixels from its top left corner. The
    /// middle of the first pixel is (0.5, 0.5).
    public func windowPoint(atPixelX x: Double, y: Double) -> WindowPoint {
        WindowPoint(x: x / scale, y: y / scale)
    }
}

/// Descriptions and mirrors (`dump`) never contain the picture.
extension CapturedImage: CustomStringConvertible, CustomReflectable {
    public var description: String { "image(\(pixelWidth)x\(pixelHeight))" }

    public var customMirror: Mirror {
        Mirror(self, children: ["pixelWidth": pixelWidth, "pixelHeight": pixelHeight, "scale": scale])
    }
}

/// The size of the image to ask for, chosen so that one scale converts both directions. The
/// system stretches the whole window to exactly that size, so the conversion does not depend on
/// which display's scale it picked for a window on two displays or in a scaled mode.
struct CaptureGeometry: Equatable {
    /// Sizes closer than this, in points, are the same.
    static let tolerance = 0.25
    /// The most that rounding to whole pixels may move the far edge, in points. Together with
    /// `tolerance` it keeps every conversion within one point.
    static let maxDistortion = 0.75

    let width: Int
    let height: Int
    let scale: Double

    /// Nil when no image size within the limit shows the window without distortion.
    init?(window: CGSize, pixelsPerPoint: Double) {
        let (w, h) = (Double(window.width), Double(window.height))
        guard w.isFinite, h.isFinite, pixelsPerPoint.isFinite, w >= 1, h >= 1, pixelsPerPoint > 0 else { return nil }
        let (long, short) = (max(w, h), min(w, h))
        // Tolerates rounding noise such as 2559.9999.
        let longest = Int(min(long * pixelsPerPoint + 1e-6, Double(CapturedImage.maxSide)))
        guard longest >= 1 else { return nil }
        // A reduced size rarely has whole pixels in both directions. A slightly smaller long side
        // whose short side is nearly whole avoids the distortion; the longest one wins a tie.
        func error(_ pixels: Int) -> Double {
            let other = short * Double(pixels) / long
            return (abs(other - other.rounded()) * 1e4).rounded()
        }
        let candidates = stride(from: longest, through: max(1, longest * 9 / 10), by: -1)
        guard let pixels = candidates.min(by: { error($0) < error($1) }) else { return nil }
        scale = Double(pixels) / long
        let other = (short * scale).rounded()
        guard other >= 1, abs(other / scale - short) <= Self.maxDistortion else { return nil }
        (width, height) = w >= h ? (pixels, Int(other)) : (Int(other), pixels)
    }

    static func isSame(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}

/// The asked size says nothing about a shadow, because the system stretches whatever it draws to it.
/// But a shadow fades out on all four sides, and content that was not stretched ends before one of them.
enum WindowBorder {
    /// Of 255. A translucent window lies above it.
    private static let faint: UInt8 = 25

    /// Nothing at all was drawn, not even a shadow, as for a window that has not drawn itself yet.
    static func isBlank(_ image: CGImage) -> Bool { strongestAlpha(in: image) == 0 }

    /// True when one of the four outermost lines is nearly transparent: a shadow, content that does not
    /// fill the picture, or a window that draws nothing up to its frame, which looks the same. Also true
    /// when it cannot be told.
    static func hasGap(in image: CGImage) -> Bool {
        strongestAlphas(in: image).contains { ($0 ?? 0) <= faint }
    }

    /// Of the top, bottom, left and right line. Nil where it cannot be told.
    static func strongestAlphas(in image: CGImage) -> [UInt8?] {
        let (width, height) = (image.width, image.height)
        return [
            CGRect(x: 0, y: 0, width: width, height: 1), CGRect(x: 0, y: height - 1, width: width, height: 1),
            CGRect(x: 0, y: 0, width: 1, height: height), CGRect(x: width - 1, y: 0, width: 1, height: height),
        ].map { line in image.cropping(to: line).flatMap(strongestAlpha) }
    }

    private static func strongestAlpha(in image: CGImage) -> UInt8? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { buffer in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return isDrawn ? stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }.max() : nil
    }
}

enum PNG {
    static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
