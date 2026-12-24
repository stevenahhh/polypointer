import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import CaptureDriver

/// Buffers made here, without a capture.
struct FrameTests {
    private func buffer(width: Int, height: Int, screenRect: CGRect?) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
        let made = try #require(pixels)
        CVPixelBufferLockBaseAddress(made, [])
        let base = try #require(CVPixelBufferGetBaseAddress(made))
        memset(base, 0, CVPixelBufferGetBytesPerRow(made) * height)
        // The second pixel of the last line: blue 10, green 20, red 200, opaque.
        let last = CVPixelBufferGetBytesPerRow(made) * (height - 1)
        for (offset, value) in [UInt8(10), 20, 200, 255].enumerated() {
            base.storeBytes(of: value, toByteOffset: last + 4 + offset, as: UInt8.self)
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        let sample = try CMSampleBuffer(
            imageBuffer: made, formatDescription: CMVideoFormatDescription(imageBuffer: made),
            sampleTiming: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid))
        let list = try #require(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary])
        if let screenRect {
            list[0][SCStreamFrameInfo.screenRect.rawValue] = screenRect.dictionaryRepresentation
        }
        return sample
    }

    @Test func pictureAndWindowSizeAreRead() throws {
        let sample = try buffer(width: 37, height: 11, screenRect: CGRect(x: -5, y: 9, width: 18.5, height: 5.5))
        let frame = try #require(LiveCaptureSystem.frame(from: sample))
        #expect(frame.image.width == 37 && frame.image.height == 11)
        #expect(frame.windowSize == CGSize(width: 18.5, height: 5.5))
        let pixel = try #require(frame.image.cropping(to: CGRect(x: 1, y: 10, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(rgba == [200, 20, 10, 255])
    }

    @Test func aMissingRectangleIsNotReplaced() throws {
        let frame = try #require(LiveCaptureSystem.frame(from: buffer(width: 8, height: 8, screenRect: nil)))
        #expect(frame.windowSize == nil)
    }
}
