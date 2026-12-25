import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// The part of ScreenCaptureKit a capture needs. A call may block, and may never answer.
protocol CaptureSystem: Sendable {
    /// Never shows a system prompt.
    func isPermitted() -> Bool
    /// Every window that can be captured. Fails with `permissionMissing` when the system refuses.
    func windows(_ done: @escaping @Sendable (Result<[any ShareableWindow], CaptureError>) -> Void)
}

protocol ShareableWindow: Sendable {
    /// Nil when the system does not name the owner.
    var window: WindowRef? { get }
    /// In points, when the windows were listed.
    var size: CGSize { get }
    func filter() -> any CaptureFilter
}

/// Limits a capture to one window.
protocol CaptureFilter: Sendable {
    var contentSize: CGSize { get }
    var pixelsPerPoint: Double { get }
    /// The whole window stretched to exactly this many pixels.
    func frame(width: Int, height: Int, _ done: @escaping @Sendable (Result<CapturedFrame, CaptureError>) -> Void)
}

struct CapturedFrame: Sendable {
    let image: CGImage
    /// In points, when the picture was taken. Nil when the system did not say, as on macOS 27.3.
    let windowSize: CGSize?
}

struct LiveCaptureSystem: CaptureSystem {
    /// All are set only by `CaptureProbe`.
    var includesShadow = false
    var includesCursor = false
    var onBuffer: (@Sendable (CMSampleBuffer) -> Void)?

    func isPermitted() -> Bool { Permissions().isGranted(.screenRecording) }

    func windows(_ done: @escaping @Sendable (Result<[any ShareableWindow], CaptureError>) -> Void) {
        // Not only windows on screen, so that a missing window is told apart from a hidden one.
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            done(content.map { .success($0.windows.map { LiveWindow(shared: $0, system: self) }) } ?? .failure(Self.translate(error)))
        }
    }

    static func translate(_ error: (any Error)?) -> CaptureError {
        (error as? SCStreamError)?.code == .userDeclined ? .permissionMissing : .unavailable
    }

    /// The image is the window's frame and nothing else: no shadow, no other window, no cursor of
    /// the human, and not clipped where the window leaves the display.
    static func configuration(width: Int, height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = false
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.includeChildWindows = false
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // White behind transparent parts would hide a shadow from `WindowBorder`.
        configuration.shouldBeOpaque = false
        configuration.colorSpaceName = CGColorSpace.sRGB
        return configuration
    }

    /// Nil when the buffer holds no picture. ScreenCaptureKit documents `screenRect` for the frames of a
    /// stream and promises it to no call that takes a single picture. If it comes, its size must be the
    /// window's. Without it, a resize that is taken back during the picture call gives wrong points.
    static func frame(from buffer: CMSampleBuffer) -> CapturedFrame? {
        guard let pixels = buffer.imageBuffer, let image = image(from: pixels) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
        let details = (attachments as? [[SCStreamFrameInfo: Any]])?.first
        let rect = (details?[.screenRect] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        return CapturedFrame(image: image, windowSize: rect?.size)
    }

    private static func image(from buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let (height, bytesPerRow) = (CVPixelBufferGetHeight(buffer), CVPixelBufferGetBytesPerRow(buffer))
        // A copy, because the system reuses the buffer.
        guard let provider = CGDataProvider(data: Data(bytes: base, count: bytesPerRow * height) as CFData) else { return nil }
        let layout = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        return CGImage(
            width: CVPixelBufferGetWidth(buffer), height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: space, bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// `@unchecked` because the system object is only read, by one step of one capture after the other.
private struct LiveWindow: ShareableWindow, @unchecked Sendable {
    let shared: SCWindow
    let system: LiveCaptureSystem

    var window: WindowRef? {
        shared.owningApplication.map { WindowRef(pid: $0.processID, windowID: shared.windowID) }
    }

    var size: CGSize { shared.frame.size }

    func filter() -> any CaptureFilter { LiveFilter(filter: SCContentFilter(desktopIndependentWindow: shared), system: system) }
}

/// `@unchecked` for the same reason as `LiveWindow`.
private struct LiveFilter: CaptureFilter, @unchecked Sendable {
    let filter: SCContentFilter
    let system: LiveCaptureSystem

    var contentSize: CGSize { filter.contentRect.size }
    var pixelsPerPoint: Double { Double(filter.pointPixelScale) }

    func frame(width: Int, height: Int, _ done: @escaping @Sendable (Result<CapturedFrame, CaptureError>) -> Void) {
        let configuration = LiveCaptureSystem.configuration(width: width, height: height)
        if system.includesShadow { configuration.ignoreShadowsSingleWindow = false }
        if system.includesCursor { configuration.showsCursor = true }
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration) { [system] buffer, error in
            if let buffer { system.onBuffer?(buffer) }
            done(buffer.flatMap(LiveCaptureSystem.frame).map { .success($0) } ?? .failure(LiveCaptureSystem.translate(error)))
        }
    }
}
