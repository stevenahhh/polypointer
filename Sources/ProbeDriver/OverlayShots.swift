import AppKit
@preconcurrency import ScreenCaptureKit

/// Screenshots that show only windows of ProbeDriver and ProbeTarget, never anything of the person.
@MainActor
enum OverlayShots {
    /// One image per display, saved as PNG in the log directory. Empty when macOS refuses.
    static func take(_ name: String, target: pid_t?, log: GateLog) async -> [(display: CGRect, image: CGImage)] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
        let own = content.applications.filter { $0.processID == getpid() || $0.processID == target }
        var shots: [(CGRect, CGImage)] = []
        for (index, display) in content.displays.enumerated() {
            let filter = SCContentFilter(display: display, including: own, exceptingWindows: [])
            let settings = SCStreamConfiguration()
            settings.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            settings.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            settings.showsCursor = false
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: settings) else { continue }
            let file = "overlay-\(name)-display\(index + 1)"
            if !save(image, file) { log.note("\(file).png is not of this run: it was there already, or could not be written") }
            shots.append((display.frame, image))
        }
        return shots
    }

    /// False when a picture of that name was there already. That one stays.
    @discardableResult
    static func save(
        _ image: CGImage, _ name: String, in directory: String? = ProcessInfo.processInfo.environment["POLY_LOG_DIR"]
    ) -> Bool {
        guard let directory, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return false }
        guard Run.create(png, at: "\(directory)/\(name).png") else {
            Run.say("\(name).png is not of this run: it was there already, or could not be written. Use a new log directory")
            return false
        }
        return true
    }

    /// Whether a drawn cursor is in `rect` (points of the display): a strong color and white text or
    /// outline, each on a noticeable part of it.
    static func showsCursor(in image: CGImage, display: CGRect, rect: CGRect) -> Bool {
        let share = ink(in: image, display: display, rect: rect)
        return share.strong > 0.1 && share.white > 0.03
    }

    static func ink(in image: CGImage, display: CGRect, rect: CGRect) -> (strong: Double, white: Double) {
        let scale = CGFloat(image.width) / display.width
        let area = CGRect(
            x: (rect.minX - display.minX) * scale, y: (rect.minY - display.minY) * scale, width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard let part = image.cropping(to: area) else { return (0, 0) }
        var pixels = [UInt8](repeating: 0, count: part.width * part.height * 4)
        let isDrawn = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: part.width, height: part.height, bitsPerComponent: 8, bytesPerRow: part.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
            return true
        }
        guard isDrawn, !pixels.isEmpty else { return (0, 0) }
        var strong = 0, white = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let color = pixels[offset..<(offset + 3)]
            guard pixels[offset + 3] > 200, let low = color.min(), let high = color.max() else { continue }
            if high - low > 60 { strong += 1 } else if low > 230 { white += 1 }
        }
        let count = Double(pixels.count / 4)
        return (Double(strong) / count, Double(white) / count)
    }
}
