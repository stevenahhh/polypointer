import CoreGraphics
import ScreenCaptureKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// The part of ScreenCaptureKit a capture needs. A call may never return.
protocol CaptureSystem: Sendable {
    /// Never shows a system prompt.
    func isPermitted() -> Bool
    /// Every window that can be captured. Throws `CaptureError.permissionMissing` when the system refuses.
    func windows() async throws -> [any ShareableWindow]
}

/// Stays inside the task of one capture, like the system object behind it.
protocol ShareableWindow {
    /// Nil when the system does not name the owner.
    var window: WindowRef? { get }
    /// In points, when the windows were listed.
    var size: CGSize { get }
    func filter() -> any CaptureFilter
}

/// Limits a capture to one window.
protocol CaptureFilter {
    var contentSize: CGSize { get }
    var pixelsPerPoint: Double { get }
    /// The whole window stretched to exactly this many pixels.
    func image(width: Int, height: Int) async throws -> CGImage
}

struct LiveCaptureSystem: CaptureSystem {
    func isPermitted() -> Bool { Permissions().isGranted(.screenRecording) }

    func windows() async throws -> [any ShareableWindow] {
        do {
            // Not only windows on screen, so that a missing window is told apart from a hidden one.
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                .windows.map(LiveWindow.init)
        } catch {
            throw Self.translate(error)
        }
    }

    static func translate(_ error: any Error) -> CaptureError {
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
        configuration.colorSpaceName = CGColorSpace.sRGB
        return configuration
    }
}

private struct LiveWindow: ShareableWindow {
    let shared: SCWindow

    var window: WindowRef? {
        shared.owningApplication.map { WindowRef(pid: $0.processID, windowID: shared.windowID) }
    }

    var size: CGSize { shared.frame.size }

    func filter() -> any CaptureFilter { LiveFilter(filter: SCContentFilter(desktopIndependentWindow: shared)) }
}

private struct LiveFilter: CaptureFilter {
    let filter: SCContentFilter

    var contentSize: CGSize { filter.contentRect.size }
    var pixelsPerPoint: Double { Double(filter.pointPixelScale) }

    func image(width: Int, height: Int) async throws -> CGImage {
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: LiveCaptureSystem.configuration(width: width, height: height))
        } catch {
            throw LiveCaptureSystem.translate(error)
        }
    }
}
